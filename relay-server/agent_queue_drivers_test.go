package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"os"
	"strings"
	"sync"
	"testing"
	"time"

	amqp "github.com/rabbitmq/amqp091-go"
)

func driverTestAgentHandler(queue agentQueueBackend) http.HandlerFunc {
	return agentQueueHandler(queue, func(_ context.Context, bearer string) string {
		switch bearer {
		case "Bearer writer", "Bearer reader":
			return "test-account"
		case "Bearer other-account":
			return "another-account"
		default:
			return ""
		}
	})
}

func TestAgentQueueGoDefaultReplayAndReset(t *testing.T) {
	cfg := agentQueueConfig{}
	queue, closeQueue, err := cfg.open(nil)
	if err != nil {
		t.Fatal(err)
	}
	defer closeQueue()
	if _, ok := queue.(*goAgentQueue); !ok {
		t.Fatal("unset driver did not select Go storage")
	}

	first, tail := checkAgentQueueDriverReplay(t, queue)
	handler := driverTestAgentHandler(queue)
	if page := readTestAgentPage(t, handler, "reader", firstTestAgentStream, tail, ""); page.Gap || page.Cursor != tail || len(page.Entries) != 0 {
		t.Fatal("unexpected caught-up Go page")
	}
	if got := appendTestAgentEntry(t, handler, "writer", firstTestAgentStream, testAgentQueueRequest(1, 4)); got != first {
		t.Fatal("Go driver did not preserve retry receipt")
	}

	restarted, release, err := cfg.open(nil)
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	handler = driverTestAgentHandler(restarted)
	if page := readTestAgentPage(t, handler, "reader", firstTestAgentStream, tail, ""); !page.Gap || page.Cursor != "" || len(page.Entries) != 0 {
		t.Fatal("new process must report a gap for Go storage")
	}
}

func TestAgentQueueGoRetentionAndQuotas(t *testing.T) {
	queue := &goAgentQueue{index: newAgentQueueIndex()}
	handler := driverTestAgentHandler(queue)
	first := appendTestAgentEntry(t, handler, "writer", firstTestAgentStream, testAgentQueueRequest(1, 1))
	for i := 2; i <= agentQueueMaxEvents+1; i++ {
		appendTestAgentEntry(t, handler, "writer", firstTestAgentStream, testAgentQueueRequest(i, byte(i)))
	}
	page := readTestAgentPage(t, handler, "reader", firstTestAgentStream, first, "1")
	if !page.Gap || len(page.Entries) != 1 || page.Entries[0].ID != testAgentQueueRequest(2, 0).ID {
		t.Fatal("trimmed Go cursor did not recover from retained head")
	}
	if got := appendTestAgentEntry(t, handler, "writer", firstTestAgentStream, testAgentQueueRequest(1, 4)); got != first {
		t.Fatal("Go driver did not retain retry receipt after trimming")
	}
	for i := 1; i < agentQueueAccountStreams; i++ {
		appendTestAgentEntry(t, handler, "writer", fmt.Sprintf("%064x", i), testAgentQueueRequest(1, 1))
	}
	req := testAgentQueueRequest(1, 1)
	result := performAgentQueueRequest(handler, http.MethodPost, "writer", secondTestAgentStream, "", &req)
	if result.Code != http.StatusTooManyRequests {
		t.Fatalf("Go account quota response %d", result.Code)
	}

	keys := newAgentQueueKeys("test-account", firstTestAgentStream)
	future := time.Now().Add(agentQueueRetention + time.Second).UnixMilli()
	page = queue.index.page(keys, page.Cursor, 1, future)
	if !page.Gap || page.Cursor != "" || len(page.Entries) != 0 || queue.index.bytes != 0 {
		t.Fatal("Go driver returned expired events or retained idle ciphertext")
	}
}

func TestAgentQueueExplicitDriverConfiguration(t *testing.T) {
	for _, config := range []agentQueueConfig{
		{driver: "local-file"},
		{driver: "redis"},
		{driver: "redis", redisURL: "https://synthetic:unique-placeholder@localhost"},
		{driver: "rabbitmq"},
		{driver: "rabbitmq", rabbitURL: "https://synthetic:unique-placeholder@localhost"},
		{driver: "rabbitmq", rabbitURL: "amqp://localhost?heartbeat=0"},
		{driver: "rabbitmq", rabbitURL: "amqp://localhost", rabbitStream: "bad/name"},
	} {
		if _, _, err := config.open(nil); err == nil || strings.Contains(err.Error(), "unique-placeholder") {
			t.Fatalf("invalid %q driver should fail with a credential-free startup error", config.driver)
		}
	}

	fixture := newAgentQueueRedisFixture(t)
	client, _ := fixture.start(t)
	queue, release, err := (agentQueueConfig{driver: "redis"}).open(&Backplane{rdb: client})
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	if redisQueue, ok := queue.(*redisAgentQueue); !ok || redisQueue.redis != client {
		t.Fatal("explicit Redis did not select the broker connection")
	}
	checkAgentQueueDriverReplay(t, queue)
}

func TestAgentQueueRabbitMQRealBrokerReplayRetryAndWriterLock(t *testing.T) {
	rabbitURL := os.Getenv("AGENT_QUEUE_TEST_RABBITMQ_URL")
	if rabbitURL == "" {
		t.Skip("AGENT_QUEUE_TEST_RABBITMQ_URL is required for the RabbitMQ integration")
	}
	var suffix [8]byte
	if _, err := rand.Read(suffix[:]); err != nil {
		t.Fatal(err)
	}
	stream := "rxcode-agent-queue-test-" + hex.EncodeToString(suffix[:])
	config := agentQueueConfig{driver: "rabbitmq", rabbitURL: rabbitURL, rabbitStream: stream}
	defer func() {
		conn, err := amqp.Dial(rabbitURL)
		if err != nil {
			return
		}
		defer func() { _ = conn.Close() }()
		if channel, err := conn.Channel(); err == nil {
			_, _ = channel.QueueDelete(stream, false, false, false)
		}
	}()

	queue, release, err := config.open(nil)
	if err != nil {
		t.Fatal(err)
	}
	defer release()
	first, tail := checkAgentQueueDriverReplay(t, queue)
	if _, stopOther, err := config.open(nil); err == nil {
		stopOther()
		t.Fatal("the same RabbitMQ stream allowed two relay writers")
	}

	// The RabbitMQ stream must remain replayable after the writer disconnects
	// and the in-process index is discarded. The same readers are independent.
	release()
	var reopened agentQueueBackend
	var closeReopened func()
	deadline := time.Now().Add(5 * time.Second)
	for {
		reopened, closeReopened, err = config.open(nil)
		if err == nil {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal(err)
		}
		time.Sleep(25 * time.Millisecond)
	}
	defer closeReopened()
	handler := driverTestAgentHandler(reopened)
	page := readTestAgentPage(t, handler, "reader", firstTestAgentStream, first, "")
	if page.Gap || page.Cursor != tail || len(page.Entries) != 2 ||
		page.Entries[0].ID != testAgentQueueRequest(2, 0).ID ||
		page.Entries[1].ID != testAgentQueueRequest(3, 0).ID {
		t.Fatalf("RabbitMQ startup did not restore the replay tail: %+v", page)
	}
	if got := appendTestAgentEntry(t, handler, "writer", firstTestAgentStream, testAgentQueueRequest(1, 5)); got != first {
		t.Fatal("RabbitMQ restart lost the idempotency receipt")
	}
}

func checkAgentQueueDriverReplay(t *testing.T, queue agentQueueBackend) (string, string) {
	t.Helper()
	writer := driverTestAgentHandler(queue)
	reader := driverTestAgentHandler(queue)
	first := testAgentQueueRequest(1, 1)
	firstCursor := appendTestAgentEntry(t, writer, "writer", firstTestAgentStream, first)
	second := testAgentQueueRequest(2, 2)
	secondCursor := appendTestAgentEntry(t, writer, "writer", firstTestAgentStream, second)
	retry := testAgentQueueRequest(1, 3)
	if got := appendTestAgentEntry(t, reader, "reader", firstTestAgentStream, retry); got != firstCursor {
		t.Fatal("same accepted ID returned a different cursor")
	}
	page := readTestAgentPage(t, reader, "reader", firstTestAgentStream, "", "1")
	if page.Gap || page.Cursor != firstCursor || len(page.Entries) != 1 || !bytes.Equal(page.Entries[0].Envelope, first.Envelope) {
		t.Fatalf("unexpected first replay page: %+v", page)
	}
	page = readTestAgentPage(t, reader, "reader", firstTestAgentStream, firstCursor, "")
	if page.Gap || page.Cursor != secondCursor || len(page.Entries) != 1 || !bytes.Equal(page.Entries[0].Envelope, second.Envelope) {
		t.Fatalf("unexpected resumed replay page: %+v", page)
	}
	page = readTestAgentPage(t, writer, "writer", firstTestAgentStream, "", "1")
	if page.Gap || page.Cursor != firstCursor {
		t.Fatal("one reader consumed another reader's replay")
	}
	for _, isolation := range []struct{ token, scope string }{{"other-account", firstTestAgentStream}, {"reader", secondTestAgentStream}} {
		page = readTestAgentPage(t, reader, isolation.token, isolation.scope, firstCursor, "")
		if !page.Gap || page.Cursor != "" || len(page.Entries) != 0 {
			t.Fatal("cursor crossed account or stream scope")
		}
	}

	var group sync.WaitGroup
	third := testAgentQueueRequest(3, 3)
	cursors := make(chan string, 16)
	for range cap(cursors) {
		group.Add(1)
		go func() {
			defer group.Done()
			result := performAgentQueueRequest(writer, http.MethodPost, "writer", firstTestAgentStream, "", &third)
			var response struct{ Cursor string }
			if result.Code != http.StatusOK || json.Unmarshal(result.Body.Bytes(), &response) != nil || response.Cursor == "" {
				t.Errorf("concurrent duplicate returned HTTP %d", result.Code)
				return
			}
			cursors <- response.Cursor
		}()
	}
	group.Wait()
	close(cursors)
	page = readTestAgentPage(t, reader, "reader", firstTestAgentStream, secondCursor, "")
	if page.Gap || len(page.Entries) != 1 || page.Entries[0].ID != third.ID {
		t.Fatal("concurrent retries did not agree on one append")
	}
	for cursor := range cursors {
		if cursor != page.Cursor {
			t.Fatal("concurrent retries returned different cursors")
		}
	}
	return firstCursor, page.Cursor
}

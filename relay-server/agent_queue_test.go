package main

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/json"
	"fmt"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/redis/go-redis/v9"
)

const firstTestAgentStream = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
const secondTestAgentStream = "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"

func TestAgentQueueRedisOrderedReplayRetryAndIsolation(t *testing.T) {
	fixture := newAgentQueueRedisFixture(t)
	client, stop := fixture.start(t)
	writer := testAgentQueueHandler(client)
	reader := testAgentQueueHandler(client)

	first := testAgentQueueRequest(1, 1)
	second := testAgentQueueRequest(2, 2)
	firstCursor := appendTestAgentEntry(t, writer, "writer", firstTestAgentStream, first)
	secondCursor := appendTestAgentEntry(t, writer, "writer", firstTestAgentStream, second)
	retry := testAgentQueueRequest(1, 3)
	retry.ID = strings.ToUpper(first.ID)
	if cursor := appendTestAgentEntry(t, reader, "reader", firstTestAgentStream, retry); cursor != firstCursor {
		t.Fatalf("retry cursor %q, want %q", cursor, firstCursor)
	}

	page := readTestAgentPage(t, reader, "reader", firstTestAgentStream, "", "1")
	if page.Gap || page.Cursor != firstCursor || len(page.Entries) != 1 ||
		page.Entries[0].ID != first.ID || !bytes.Equal(page.Entries[0].Envelope, first.Envelope) {
		t.Fatalf("unexpected first page: %+v", page)
	}

	// Restart Redis with the same AOF and use a fresh relay handler/client.
	stop()
	client, _ = fixture.start(t)
	reader = testAgentQueueHandler(client)
	page = readTestAgentPage(t, reader, "reader", firstTestAgentStream, firstCursor, "")
	if page.Gap || page.Cursor != secondCursor || len(page.Entries) != 1 || page.Entries[0].ID != second.ID {
		t.Fatalf("unexpected resumed page: %+v", page)
	}
	page = readTestAgentPage(t, reader, "reader", firstTestAgentStream, secondCursor, "")
	if page.Gap || page.Cursor != secondCursor || len(page.Entries) != 0 {
		t.Fatalf("unexpected caught-up page: %+v", page)
	}

	for _, scope := range []struct{ token, stream string }{
		{"other-account", firstTestAgentStream},
		{"reader", secondTestAgentStream},
	} {
		page = readTestAgentPage(t, reader, scope.token, scope.stream, secondCursor, "")
		if !page.Gap || page.Cursor != "" || len(page.Entries) != 0 {
			t.Fatalf("read across account or stream scope: %+v", page)
		}
	}
	appendTestAgentEntry(t, reader, "other-account", firstTestAgentStream, testAgentQueueRequest(3, 5))
	page = readTestAgentPage(t, reader, "reader", firstTestAgentStream, secondCursor, "")
	if page.Gap || len(page.Entries) != 0 {
		t.Fatal("a write in another account modified the requested stream")
	}
}

func TestAgentQueueRedisConcurrentCopiesAndBoundedReplay(t *testing.T) {
	client, _ := newAgentQueueRedisFixture(t).start(t)
	handler := testAgentQueueHandler(client)
	original := testAgentQueueRequest(1, 1)
	const writers = 24
	var wg sync.WaitGroup
	results := make(chan string, writers)
	for i := 0; i < writers; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			response := performAgentQueueRequest(handler, http.MethodPost, "writer", firstTestAgentStream, "", &original)
			var reply struct{ Cursor string }
			if response.Code != http.StatusOK || json.Unmarshal(response.Body.Bytes(), &reply) != nil {
				t.Errorf("concurrent retry failed: HTTP %d", response.Code)
			}
			results <- reply.Cursor
		}()
	}
	wg.Wait()
	close(results)
	first := ""
	for cursor := range results {
		if first != "" && cursor != first {
			t.Fatalf("duplicate appends got different cursors %q and %q", first, cursor)
		}
		first = cursor
	}

	// Trim the oldest replay entry, then resume through the retained tail.
	for i := 2; i <= 257; i++ {
		appendTestAgentEntry(t, handler, "writer", firstTestAgentStream, testAgentQueueRequest(i, byte(i)))
	}
	page := readTestAgentPage(t, handler, "reader", firstTestAgentStream, first, "64")
	if !page.Gap || len(page.Entries) != 64 || page.Entries[0].ID != testAgentQueueRequest(2, 0).ID {
		t.Fatalf("expected explicit trimmed head gap; gap=%t entries=%d", page.Gap, len(page.Entries))
	}
	count := len(page.Entries)
	for len(page.Entries) > 0 {
		page = readTestAgentPage(t, handler, "reader", firstTestAgentStream, page.Cursor, "64")
		if page.Gap {
			t.Fatal("unexpected gap while replaying retained events")
		}
		for _, entry := range page.Entries {
			count++
			if entry.ID != testAgentQueueRequest(count+1, 0).ID {
				t.Fatalf("replay reordered at event %d: %s", count+1, entry.ID)
			}
		}
	}
	if count != 256 {
		t.Fatalf("retained %d entries, want 256", count)
	}
	if cursor := appendTestAgentEntry(t, handler, "writer", firstTestAgentStream, original); cursor != first {
		t.Fatal("retry of trimmed event duplicated the append")
	}

	// Simulate a stream whose keys expired. The old resume cursor must not
	// look like a normal empty page, even after a later append.
	keys := newAgentQueueKeys("test-account", firstTestAgentStream)
	if err := client.Del(t.Context(), keys.redisStream(), keys.redisStream()+":receipts", keys.redisStream()+":receipt-order").Err(); err != nil {
		t.Fatal(err)
	}
	page = readTestAgentPage(t, handler, "reader", firstTestAgentStream, first, "")
	if !page.Gap || page.Cursor != "" || len(page.Entries) != 0 {
		t.Fatal("expired stream did not report a cursor gap")
	}
}

func TestAgentQueueRedisAuthenticationValidationAndLimits(t *testing.T) {
	client, _ := newAgentQueueRedisFixture(t).start(t)
	var verifications atomic.Int32
	handler := agentQueueHandler(&redisAgentQueue{redis: client}, func(_ context.Context, bearer string) string {
		verifications.Add(1)
		if bearer == "Bearer writer" {
			return "test-account"
		}
		return ""
	})
	req := testAgentQueueRequest(1, 1)
	if result := performAgentQueueRequest(handler, http.MethodPost, "unknown", firstTestAgentStream, "", &req); result.Code != http.StatusUnauthorized {
		t.Fatalf("unknown account got HTTP %d", result.Code)
	}
	if result := performAgentQueueRequest(handler, http.MethodGet, "writer", "invalid", "", nil); result.Code != http.StatusBadRequest {
		t.Fatalf("invalid capability got HTTP %d", result.Code)
	}
	if result := performAgentQueueRequest(handler, http.MethodGet, "writer", firstTestAgentStream, "?limit=65", nil); result.Code != http.StatusBadRequest {
		t.Fatalf("invalid page limit got HTTP %d", result.Code)
	}
	invalid := testAgentQueueRequest(1, 1)
	invalid.Envelope = []byte(`{"content":"plaintext"}`)
	if result := performAgentQueueRequest(handler, http.MethodPost, "writer", firstTestAgentStream, "", &invalid); result.Code != http.StatusBadRequest {
		t.Fatalf("invalid envelope got HTTP %d", result.Code)
	}
	oversized := testAgentQueueRequest(1, 1)
	oversized.Envelope = make([]byte, agentQueueEnvelopeLimit+1)
	if result := performAgentQueueRequest(handler, http.MethodPost, "writer", firstTestAgentStream, "", &oversized); result.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversized entry got HTTP %d", result.Code)
	}
	for i := 1; i <= 16; i++ {
		appendTestAgentEntry(t, handler, "writer", fmt.Sprintf("%064x", i), req)
	}
	if result := performAgentQueueRequest(handler, http.MethodPost, "writer", fmt.Sprintf("%064x", 17), "", &req); result.Code != http.StatusTooManyRequests {
		t.Fatalf("stream quota returned HTTP %d", result.Code)
	}
	if count := verifications.Load(); count != 2 {
		t.Fatalf("requests used %d userinfo checks, want 2", count)
	}
	if result := performAgentQueueRequest(agentQueueHandler(nil, nil), http.MethodGet, "writer", firstTestAgentStream, "", nil); result.Code != http.StatusServiceUnavailable {
		t.Fatalf("a relay without durable backing returned HTTP %d", result.Code)
	}
}

func testAgentQueueHandler(client *redis.Client) http.HandlerFunc {
	return agentQueueHandler(&redisAgentQueue{redis: client}, func(_ context.Context, bearer string) string {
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

func testAgentQueueRequest(id int, seed byte) agentQueueAppendRequest {
	raw, err := json.Marshal(Envelope{
		V:     1,
		From:  firstTestAgentStream,
		To:    secondTestAgentStream,
		Nonce: base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{seed}, 12)),
		Ct:    base64.StdEncoding.EncodeToString(bytes.Repeat([]byte{seed}, 19)),
	})
	if err != nil {
		panic(err)
	}
	return agentQueueAppendRequest{ID: fmt.Sprintf("123abc00-0000-4000-8000-%012x", id), Envelope: raw}
}

func performAgentQueueRequest(handler http.HandlerFunc, method, token, stream, query string, body *agentQueueAppendRequest) *httptest.ResponseRecorder {
	var encoded []byte
	if body != nil {
		encoded, _ = json.Marshal(body)
	}
	request := httptest.NewRequest(method, "/agent-messages"+query, bytes.NewReader(encoded))
	request.Header.Set("Authorization", "Bearer "+token)
	request.Header.Set("X-Agent-Stream", stream)
	response := httptest.NewRecorder()
	handler.ServeHTTP(response, request)
	return response
}

func appendTestAgentEntry(t *testing.T, handler http.HandlerFunc, token, stream string, body agentQueueAppendRequest) string {
	t.Helper()
	response := performAgentQueueRequest(handler, http.MethodPost, token, stream, "", &body)
	var reply struct{ Cursor string }
	if response.Code != http.StatusOK || json.Unmarshal(response.Body.Bytes(), &reply) != nil || reply.Cursor == "" {
		t.Fatalf("append failed: HTTP %d", response.Code)
	}
	return reply.Cursor
}

func readTestAgentPage(t *testing.T, handler http.HandlerFunc, token, stream, after, limit string) agentQueuePage {
	t.Helper()
	params := url.Values{"after": {after}, "limit": {limit}}
	response := performAgentQueueRequest(handler, http.MethodGet, token, stream, "?"+params.Encode(), nil)
	var reply agentQueuePage
	if response.Code != http.StatusOK || json.Unmarshal(response.Body.Bytes(), &reply) != nil || reply.Entries == nil {
		t.Fatalf("read failed: HTTP %d (%s)", response.Code, response.Body.String())
	}
	return reply
}

type agentQueueRedisFixture struct {
	binary string
	dir    string
}

func newAgentQueueRedisFixture(t *testing.T) agentQueueRedisFixture {
	t.Helper()
	binary, err := exec.LookPath("redis-server")
	if err != nil {
		t.Skip("redis-server is required for the FIFO integration test")
	}
	// Use a short Unix socket path, including on macOS.
	dir, err := os.MkdirTemp("/tmp", "rx-relay-test-")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { _ = os.RemoveAll(dir) })
	return agentQueueRedisFixture{binary: binary, dir: dir}
}

func (f agentQueueRedisFixture) start(t *testing.T) (*redis.Client, func()) {
	t.Helper()
	socket := filepath.Join(f.dir, "redis.sock")
	cmd := exec.Command(f.binary, "--port", "0", "--unixsocket", socket, "--unixsocketperm", "700",
		"--dir", f.dir, "--appendonly", "yes", "--appendfsync", "always", "--logfile", filepath.Join(f.dir, "redis.log"))
	if err := cmd.Start(); err != nil {
		t.Fatal(err)
	}
	client := redis.NewClient(&redis.Options{Network: "unix", Addr: socket, DialTimeout: 150 * time.Millisecond, MaxRetries: -1})
	stop := sync.OnceFunc(func() {
		_ = client.Close()
		_ = cmd.Process.Signal(os.Interrupt)
		_ = cmd.Wait()
	})
	t.Cleanup(stop)
	for deadline := time.Now().Add(3 * time.Second); time.Now().Before(deadline); time.Sleep(20 * time.Millisecond) {
		if err := client.Ping(t.Context()).Err(); err == nil {
			return client, stop
		}
	}
	log, _ := os.ReadFile(filepath.Join(f.dir, "redis.log"))
	t.Fatalf("local Redis did not start: %s", log)
	return nil, nil
}

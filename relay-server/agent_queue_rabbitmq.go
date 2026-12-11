package main

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"net"
	"net/url"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"

	amqp "github.com/rabbitmq/amqp091-go"
)

const (
	defaultAgentQueueRabbitStream = "rxcode.agent.queue.v1"
	agentQueueRabbitLogBytes      = 128 << 20
	agentQueueRabbitSegmentBytes  = 1 << 20
	agentQueueRabbitTimeout       = 20 * time.Second
	agentQueueRabbitPublishWait   = 5 * time.Second
)

var (
	agentQueueRabbitStreamName = regexp.MustCompile(`^[a-zA-Z0-9][a-zA-Z0-9._-]{0,127}$`)
	errAgentQueueRabbitOffline = errors.New("RabbitMQ Agent queue is unavailable")
)

// A single relay process owns admission to one durable stream. The exclusive
// AMQP queue ties that ownership to its connection, so another process cannot
// publish using a different version of the receipt index.
type rabbitAgentQueue struct {
	mu      sync.Mutex
	url     string
	stream  string
	broker  *rabbitAgentBroker
	index   *agentQueueIndex
	retryAt time.Time
}

type rabbitAgentBroker struct {
	socket   net.Conn
	conn     *amqp.Connection
	writer   *amqp.Channel
	returned <-chan amqp.Return
}

func openRabbitAgentQueue(rawURL, stream string) (*rabbitAgentQueue, error) {
	u, err := url.Parse(rawURL)
	if err != nil || u.Hostname() == "" || (u.Scheme != "amqp" && u.Scheme != "amqps") {
		return nil, errors.New("set AGENT_QUEUE_RABBITMQ_URL to an amqp:// or amqps:// URL")
	}
	if _, err := amqp.ParseURI(rawURL); err != nil {
		return nil, errors.New("invalid AGENT_QUEUE_RABBITMQ_URL")
	}
	if u.Query().Has("heartbeat") {
		seconds, err := strconv.Atoi(u.Query().Get("heartbeat"))
		if err != nil || seconds <= 0 {
			return nil, errors.New("RabbitMQ Agent queue heartbeat must be enabled")
		}
	}
	if stream == "" {
		stream = defaultAgentQueueRabbitStream
	}
	if !agentQueueRabbitStreamName.MatchString(stream) || strings.HasPrefix(stream, "amq.") {
		return nil, errors.New("invalid AGENT_QUEUE_RABBITMQ_STREAM")
	}
	queue := &rabbitAgentQueue{url: rawURL, stream: stream}
	if err := queue.ensureBroker(); err != nil {
		return nil, err
	}
	return queue, nil
}

func (q *rabbitAgentQueue) close() {
	q.mu.Lock()
	defer q.mu.Unlock()
	q.disconnect()
}

func (q *rabbitAgentQueue) disconnect() {
	if q.broker != nil {
		_ = q.broker.socket.Close()
		q.broker, q.index = nil, nil
	}
}

func (q *rabbitAgentQueue) ensureBroker() error {
	if q.broker != nil && !q.broker.conn.IsClosed() && !q.broker.writer.IsClosed() {
		return nil
	}
	if time.Now().Before(q.retryAt) {
		return errAgentQueueRabbitOffline
	}
	q.disconnect()
	broker, index, err := connectRabbitAgentQueue(q.url, q.stream)
	if err != nil {
		q.retryAt = time.Now().Add(2 * time.Second)
		return err
	}
	q.broker, q.index = broker, index
	return nil
}

func connectRabbitAgentQueue(rawURL, stream string) (*rabbitAgentBroker, *agentQueueIndex, error) {
	ctx, cancel := context.WithTimeout(context.Background(), agentQueueRabbitTimeout)
	defer cancel()
	var socket net.Conn
	conn, err := amqp.DialConfig(rawURL, amqp.Config{
		Heartbeat: 10 * time.Second,
		Dial: func(network, addr string) (net.Conn, error) {
			var dialer net.Dialer
			conn, err := dialer.DialContext(ctx, network, addr)
			if err == nil {
				socket = conn
				deadline, _ := ctx.Deadline()
				err = socket.SetDeadline(deadline)
			}
			return socket, err
		},
	})
	setupOK := false
	defer func() {
		if !setupOK && socket != nil {
			_ = socket.Close()
		}
	}()
	if err != nil {
		return nil, nil, errors.New("cannot connect or authenticate to RabbitMQ Agent queue")
	}
	// Closing the socket bounds AMQP administrative RPCs even if its heartbeat
	// goroutine replaced the read deadline during startup.
	stopDeadline := context.AfterFunc(ctx, func() { _ = socket.Close() })
	defer stopDeadline()

	writer, err := conn.Channel()
	if err != nil {
		return nil, nil, errAgentQueueRabbitOffline
	}
	if _, err := writer.QueueDeclare(stream+".writer", false, false, true, false, nil); err != nil {
		return nil, nil, errors.New("RabbitMQ Agent queue writer lock denied or already held")
	}
	if _, err := writer.QueueDeclare(stream, true, false, false, false, amqp.Table{
		"x-queue-type":                    "stream",
		"x-max-age":                       "24h",
		"x-max-length-bytes":              int64(agentQueueRabbitLogBytes),
		"x-stream-max-segment-size-bytes": int64(agentQueueRabbitSegmentBytes),
	}); err != nil {
		return nil, nil, errors.New("RabbitMQ Agent stream declaration failed; check broker support, permissions, and stream arguments")
	}
	if err := writer.Confirm(false); err != nil {
		return nil, nil, errAgentQueueRabbitOffline
	}
	broker := &rabbitAgentBroker{socket: socket, conn: conn, writer: writer,
		returned: writer.NotifyReturn(make(chan amqp.Return, 1))}
	index, err := broker.recover(ctx, stream)
	if err != nil {
		return nil, nil, err
	}
	setupOK = true
	return broker, index, nil
}

func (b *rabbitAgentBroker) recover(ctx context.Context, stream string) (*agentQueueIndex, error) {
	reader, err := b.conn.Channel()
	if err != nil {
		return nil, errAgentQueueRabbitOffline
	}
	defer func() { _ = reader.Close() }()

	// A confirmed end marker gives startup a well-defined replay boundary, even
	// for an empty broker. Consuming from the first retained offset does not
	// delete messages. Acknowledgments only replenish credit on this reader.
	var marker [16]byte
	if _, err := rand.Read(marker[:]); err != nil {
		return nil, errAgentQueueRabbitOffline
	}
	markerID := hex.EncodeToString(marker[:])
	if err := b.publish(ctx, stream, amqp.Publishing{Type: "replay-marker", MessageId: markerID}); err != nil {
		return nil, errors.New("could not confirm RabbitMQ Agent replay marker")
	}
	if err := reader.Qos(8, 0, false); err != nil {
		return nil, errAgentQueueRabbitOffline
	}
	messages, err := reader.ConsumeWithContext(ctx, stream, "", false, false, false, false, amqp.Table{"x-stream-offset": "first"})
	if err != nil {
		return nil, errors.New("could not read RabbitMQ Agent stream")
	}
	index := newAgentQueueIndex()
	for {
		select {
		case <-ctx.Done():
			return nil, errors.New("timed out recovering RabbitMQ Agent stream")
		case message, ok := <-messages:
			if !ok {
				return nil, errors.New("RabbitMQ Agent stream ended before replay completed")
			}
			if message.Type == "replay-marker" && message.MessageId == markerID {
				return index, nil
			}
			if message.Type == "agent-event" {
				if err := restoreRabbitAgentEvent(index, message.Body); err != nil {
					return nil, err
				}
			}
			if err := message.Ack(false); err != nil {
				return nil, errAgentQueueRabbitOffline
			}
		}
	}
}

func restoreRabbitAgentEvent(index *agentQueueIndex, body []byte) error {
	var event agentQueueRecord
	if err := json.Unmarshal(body, &event); err != nil {
		return errors.New("invalid record in RabbitMQ Agent stream")
	}
	account, capability, found := strings.Cut(event.Scope, ":")
	if !found || !isValidPubkeyHex(account) || !isValidPubkeyHex(capability) ||
		event.Written <= 0 || !agentQueueCursor.MatchString(event.Cursor) ||
		!agentQueueEventID.MatchString(event.ID) || len(event.Envelope) > agentQueueEnvelopeLimit {
		return errors.New("invalid record in RabbitMQ Agent stream")
	}
	keys := agentQueueKeys{account: account, member: event.Scope}
	prior, evict, allowed := index.plan(keys, event.ID, len(event.Envelope), event.Written)
	millis, sequence, _ := strings.Cut(event.Cursor, "-")
	ms, _ := strconv.ParseInt(millis, 10, 64)
	seq, _ := strconv.ParseUint(sequence, 10, 64)
	if ms > index.lastMS || (ms == index.lastMS && seq > index.lastSeq) {
		index.lastMS, index.lastSeq = ms, seq
	}
	if prior != "" {
		return nil
	}
	if !allowed {
		return errors.New("RabbitMQ Agent stream exceeded replay quotas")
	}
	index.commit(keys, event, evict)
	return nil
}

func (b *rabbitAgentBroker) publish(ctx context.Context, stream string, message amqp.Publishing) error {
	ctx, cancel := context.WithTimeout(ctx, agentQueueRabbitPublishWait)
	defer cancel()
	deadline, _ := ctx.Deadline()
	if err := b.socket.SetWriteDeadline(deadline); err != nil {
		return errAgentQueueRabbitOffline
	}
	defer func() { _ = b.socket.SetWriteDeadline(time.Time{}) }()

	message.DeliveryMode = amqp.Persistent
	confirmation, err := b.writer.PublishWithDeferredConfirmWithContext(ctx, "", stream, true, false, message)
	if err != nil || confirmation == nil {
		return errAgentQueueRabbitOffline
	}
	accepted, err := confirmation.WaitContext(ctx)
	if err != nil || !accepted {
		return errAgentQueueRabbitOffline
	}
	select {
	case <-b.returned:
		return errAgentQueueRabbitOffline
	default:
		return nil
	}
}

func (q *rabbitAgentQueue) append(ctx context.Context, keys agentQueueKeys, id string, envelope []byte) (string, error) {
	q.mu.Lock()
	defer q.mu.Unlock()
	if err := q.ensureBroker(); err != nil {
		return "", err
	}
	now := time.Now().UnixMilli()
	prior, evict, allowed := q.index.plan(keys, id, len(envelope), now)
	if prior != "" || !allowed {
		return prior, nil
	}

	cursor := q.index.nextCursor(now)
	record := agentQueueRecord{Scope: keys.member, Written: now, Cursor: cursor, ID: id, Envelope: envelope}
	body, err := json.Marshal(record)
	if err != nil {
		return "", err
	}
	if err := q.broker.publish(ctx, q.stream, amqp.Publishing{Type: "agent-event", MessageId: id, Body: body}); err != nil {
		// A timeout leaves the commit outcome unknown. Rebuild from the broker
		// before assigning new cursors or allowing an ID to be retried.
		q.disconnect()
		return "", err
	}
	q.index.commit(keys, record, evict)
	return cursor, nil
}

func (q *rabbitAgentQueue) read(_ context.Context, keys agentQueueKeys, after string, limit int) (agentQueuePage, error) {
	q.mu.Lock()
	defer q.mu.Unlock()
	if err := q.ensureBroker(); err != nil {
		return agentQueuePage{}, err
	}
	return q.index.page(keys, after, limit, time.Now().UnixMilli()), nil
}

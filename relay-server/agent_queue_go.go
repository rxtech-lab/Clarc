package main

import (
	"context"
	"crypto/rand"
	"encoding/binary"
	"strconv"
	"sync"
	"time"
)

// A stream holds the ciphertext and receipt indexes separately. Receipts
// outlive a trimmed head so that retrying a successful POST does not append it.
type agentQueueStream struct {
	account     string
	entries     []agentQueueRecord
	receipts    map[string]string
	receiptIDs  []string
	bytes       int
	lastWriteMS int64
}

type agentQueueRecord struct {
	Scope   string `json:"scope"`
	Written int64  `json:"written"`
	Cursor  string `json:"cursor"`
	ID      string `json:"id"`
	// Keep the existing envelope JSON intact in the broker log.
	Envelope []byte `json:"envelope"`
}

// The in-process index is authoritative in Go mode. In RabbitMQ mode it only
// contains confirmed records and can be rebuilt from the durable stream.
type agentQueueIndex struct {
	streams     map[string]*agentQueueStream
	accountSize map[string]int
	bytes       int
	salt        uint64
	lastMS      int64
	lastSeq     uint64
}

func newAgentQueueIndex() *agentQueueIndex {
	var salt [4]byte
	_, _ = rand.Read(salt[:])
	return &agentQueueIndex{
		streams:     make(map[string]*agentQueueStream),
		accountSize: make(map[string]int),
		salt:        uint64(binary.BigEndian.Uint32(salt[:])),
	}
}

func (q *agentQueueIndex) expireIdle(now int64) {
	cutoff := now - agentQueueRetention.Milliseconds()
	for scope, stream := range q.streams {
		if stream.lastWriteMS <= cutoff {
			q.bytes -= stream.bytes
			delete(q.streams, scope)
			q.accountSize[stream.account]--
			if q.accountSize[stream.account] == 0 {
				delete(q.accountSize, stream.account)
			}
		}
	}
}

func (q *agentQueueIndex) plan(keys agentQueueKeys, id string, size int, now int64) (prior string, evict int, allowed bool) {
	q.expireIdle(now)
	stream := q.streams[keys.member]
	if stream == nil {
		return "", 0, len(q.streams) < agentQueueGlobalStreams &&
			q.accountSize[keys.account] < agentQueueAccountStreams &&
			q.bytes+size <= agentQueueGlobalBytes
	}
	if prior = stream.receipts[id]; prior != "" {
		return prior, 0, true
	}

	cutoff := now - agentQueueRetention.Milliseconds()
	reclaimed := 0
	for _, oldest := range stream.entries {
		if oldest.Written > cutoff && len(stream.entries)-evict < agentQueueMaxEvents &&
			stream.bytes-reclaimed+size <= agentQueueStreamBytes {
			break
		}
		reclaimed += len(oldest.Envelope)
		evict++
	}
	return "", evict, q.bytes-reclaimed+size <= agentQueueGlobalBytes
}

func (q *agentQueueIndex) nextCursor(now int64) string {
	if now > q.lastMS || q.lastSeq >= 9_999_999_999 {
		q.lastMS = max(now, q.lastMS+1)
		q.lastSeq = q.salt
	} else {
		q.lastSeq++
	}
	return strconv.FormatInt(q.lastMS, 10) + "-" + strconv.FormatUint(q.lastSeq, 10)
}

func (q *agentQueueIndex) commit(keys agentQueueKeys, record agentQueueRecord, evict int) {
	stream := q.streams[keys.member]
	if stream == nil {
		stream = &agentQueueStream{account: keys.account, receipts: make(map[string]string)}
		q.streams[keys.member] = stream
		q.accountSize[keys.account]++
	} else if evict > 0 {
		for _, old := range stream.entries[:evict] {
			stream.bytes -= len(old.Envelope)
			q.bytes -= len(old.Envelope)
		}
		clear(stream.entries[:evict])
		stream.entries = stream.entries[evict:]
	}
	stream.entries = append(stream.entries, record)
	stream.bytes += len(record.Envelope)
	q.bytes += len(record.Envelope)
	stream.lastWriteMS = max(stream.lastWriteMS, record.Written)
	if len(stream.receiptIDs) == agentQueueMaxReceipts {
		delete(stream.receipts, stream.receiptIDs[0])
		stream.receiptIDs = stream.receiptIDs[1:]
	}
	stream.receiptIDs = append(stream.receiptIDs, record.ID)
	stream.receipts[record.ID] = record.Cursor
}

func (q *agentQueueIndex) page(keys agentQueueKeys, after string, limit int, now int64) agentQueuePage {
	page := agentQueuePage{Entries: make([]agentQueueEntry, 0, limit), Cursor: after}
	q.expireIdle(now)
	var entries []agentQueueRecord
	if stream := q.streams[keys.member]; stream != nil {
		entries = stream.entries
	}
	cutoff := now - agentQueueRetention.Milliseconds()
	for len(entries) > 0 && entries[0].Written <= cutoff {
		entries = entries[1:]
	}
	if after != "" {
		page.Gap = true
		for i, entry := range entries {
			if entry.Cursor == after {
				entries = entries[i+1:]
				page.Gap = false
				break
			}
		}
		if page.Gap {
			page.Cursor = ""
		}
	}

	used := 0
	for _, entry := range entries {
		if len(page.Entries) == limit || used+len(entry.Envelope) > agentQueueEnvelopeLimit {
			break
		}
		used += len(entry.Envelope)
		page.Entries = append(page.Entries, agentQueueEntry{Cursor: entry.Cursor, ID: entry.ID, Envelope: entry.Envelope})
		page.Cursor = entry.Cursor
	}
	return page
}

type goAgentQueue struct {
	mu    sync.Mutex
	index *agentQueueIndex
}

func (q *goAgentQueue) append(_ context.Context, keys agentQueueKeys, id string, envelope []byte) (string, error) {
	q.mu.Lock()
	defer q.mu.Unlock()
	now := time.Now().UnixMilli()
	prior, evict, allowed := q.index.plan(keys, id, len(envelope), now)
	if prior != "" || !allowed {
		return prior, nil
	}
	cursor := q.index.nextCursor(now)
	q.index.commit(keys, agentQueueRecord{Scope: keys.member, Written: now, Cursor: cursor, ID: id, Envelope: envelope}, evict)
	return cursor, nil
}

func (q *goAgentQueue) read(_ context.Context, keys agentQueueKeys, after string, limit int) (agentQueuePage, error) {
	q.mu.Lock()
	defer q.mu.Unlock()
	return q.index.page(keys, after, limit, time.Now().UnixMilli()), nil
}

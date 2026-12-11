package main

import (
	"context"
	"errors"

	"github.com/redis/go-redis/v9"
)

const agentQueueRedisPrefix = "relay:agent:{queue-v1}:"

type redisAgentQueue struct {
	redis *redis.Client
}

func (k agentQueueKeys) redisStream() string {
	return agentQueueRedisPrefix + "stream:" + k.member
}

func (q *redisAgentQueue) append(ctx context.Context, keys agentQueueKeys, id string, envelope []byte) (string, error) {
	stream := keys.redisStream()
	return appendAgentQueue.Run(ctx, q.redis, []string{
		stream, stream + ":receipts", stream + ":receipt-order", agentQueueRedisPrefix + "account:" + keys.account,
		agentQueueRedisPrefix + "expiry", agentQueueRedisPrefix + "sizes", agentQueueRedisPrefix + "bytes",
	}, keys.member, id, envelope, agentQueueRetention.Milliseconds(), agentQueueMaxEvents,
		agentQueueMaxReceipts, agentQueueStreamBytes, agentQueueGlobalBytes, agentQueueGlobalStreams,
		agentQueueAccountStreams).Text()
}

func (q *redisAgentQueue) read(ctx context.Context, keys agentQueueKeys, after string, limit int) (agentQueuePage, error) {
	values, err := readAgentQueue.Run(ctx, q.redis, []string{keys.redisStream()},
		after, limit, agentQueueEnvelopeLimit, agentQueueRetention.Milliseconds()).StringSlice()
	if err != nil {
		return agentQueuePage{}, err
	}
	if len(values) == 0 || (len(values)-1)%3 != 0 {
		return agentQueuePage{}, errors.New("invalid agent queue response")
	}
	page := agentQueuePage{Cursor: after, Gap: values[0] == "1", Entries: make([]agentQueueEntry, 0, (len(values)-1)/3)}
	if page.Gap {
		page.Cursor = ""
	}
	for i := 1; i < len(values); i += 3 {
		page.Cursor = values[i]
		page.Entries = append(page.Entries, agentQueueEntry{Cursor: values[i], ID: values[i+1], Envelope: []byte(values[i+2])})
	}
	return page, nil
}

// One Redis script assigns the FIFO cursor, enforces quotas, and records the
// idempotency receipt. A reply lost after commit can be retried on any pod.
var appendAgentQueue = redis.NewScript(`
local stream, receipts, receiptOrder, account, expiryIndex, sizes, bytesKey = unpack(KEYS)
local member, id, envelope, retention = unpack(ARGV)
retention = tonumber(retention)
local maxEvents = tonumber(ARGV[5])
local maxReceipts = tonumber(ARGV[6])
local maxStreamBytes = tonumber(ARGV[7])
local maxGlobalBytes = tonumber(ARGV[8])
local maxGlobalStreams = tonumber(ARGV[9])
local maxAccountStreams = tonumber(ARGV[10])

local prior = redis.call('HGET', receipts, id)
if prior then
  return prior
end

local clock = redis.call('TIME')
local now = tonumber(clock[1]) * 1000 + math.floor(tonumber(clock[2]) / 1000)
local expiry = now + retention
local cutoff = now - retention
local storedBytes = tonumber(redis.call('GET', bytesKey)) or 0
for _, expired in ipairs(redis.call('ZRANGEBYSCORE', expiryIndex, '-inf', now)) do
  storedBytes = storedBytes - (tonumber(redis.call('HGET', sizes, expired)) or 0)
  redis.call('HDEL', sizes, expired)
  redis.call('ZREM', expiryIndex, expired)
end
redis.call('SET', bytesKey, storedBytes, 'PX', retention)
redis.call('ZREMRANGEBYSCORE', account, '-inf', now)

if not redis.call('ZSCORE', expiryIndex, member) and
   (redis.call('ZCARD', expiryIndex) >= maxGlobalStreams or redis.call('ZCARD', account) >= maxAccountStreams) then
  return ''
end

local streamBytes = tonumber(redis.call('HGET', sizes, member)) or 0
local remaining = redis.call('XLEN', stream)
local evict = {}
local boundary = '-'
while remaining > 0 do
  local oldest = redis.call('XRANGE', stream, boundary, '+', 'COUNT', 1)[1]
  local millis = tonumber(string.match(oldest[1], '^(%d+)-'))
  if millis > cutoff and remaining < maxEvents and streamBytes + #envelope <= maxStreamBytes then
    break
  end
  table.insert(evict, oldest[1])
  boundary = '(' .. oldest[1]
  remaining = remaining - 1
  streamBytes = streamBytes - #oldest[2][4]
  storedBytes = storedBytes - #oldest[2][4]
end

if storedBytes + #envelope > maxGlobalBytes then
  return ''
end
if #evict > 0 then
  redis.call('XDEL', stream, unpack(evict))
end

local cursor = redis.call('XADD', stream, '*', 'id', id, 'envelope', envelope)
redis.call('HSET', receipts, id, cursor)
redis.call('RPUSH', receiptOrder, id)
if redis.call('LLEN', receiptOrder) > maxReceipts then
  redis.call('HDEL', receipts, redis.call('LPOP', receiptOrder))
end

redis.call('ZADD', expiryIndex, expiry, member)
redis.call('ZADD', account, expiry, member)
redis.call('HSET', sizes, member, streamBytes + #envelope)
redis.call('SET', bytesKey, storedBytes + #envelope)
for _, key in ipairs(KEYS) do
  redis.call('PEXPIREAT', key, expiry)
end
return cursor
`)

// Read from retained head when no cursor exists. An expired cursor is reported
// explicitly, so a consumer can fetch a one-off transcript baseline.
var readAgentQueue = redis.NewScript(`
local stream = KEYS[1]
local after, limit, budget, retention = unpack(ARGV)
local clock = redis.call('TIME')
local now = tonumber(clock[1]) * 1000 + math.floor(tonumber(clock[2]) / 1000)
local head = string.format('%.0f-0', now - tonumber(retention) + 1)
local gap = '0'
local start = head
if after ~= '' then
  if #redis.call('XRANGE', stream, after, after, 'COUNT', 1) == 1 and
     tonumber(string.match(after, '^(%d+)-')) >= now - tonumber(retention) + 1 then
    start = '(' .. after
  else
    gap = '1'
  end
end

local result = {gap}
local used = 0
for _, event in ipairs(redis.call('XRANGE', stream, start, '+', 'COUNT', limit)) do
  local id, envelope = event[2][2], event[2][4]
  if used + #envelope > tonumber(budget) and #result > 1 then
    break
  end
  table.insert(result, event[1])
  table.insert(result, id)
  table.insert(result, envelope)
  used = used + #envelope
end
return result
`)

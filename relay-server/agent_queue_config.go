package main

import (
	"context"
	"errors"
	"net/url"
	"strings"
	"time"

	"github.com/redis/go-redis/v9"
)

type agentQueueConfig struct {
	driver       string
	redisURL     string
	rabbitURL    string
	rabbitStream string
}

func (c agentQueueConfig) driverName() string {
	if name := strings.ToLower(strings.TrimSpace(c.driver)); name != "" {
		return name
	}
	return "go"
}

func (c agentQueueConfig) open(backplane *Backplane) (agentQueueBackend, func(), error) {
	noop := func() {}
	switch c.driverName() {
	case "go":
		return &goAgentQueue{index: newAgentQueueIndex()}, noop, nil
	case "redis":
		if c.redisURL == "" && backplane != nil {
			return &redisAgentQueue{redis: backplane.rdb}, noop, nil
		}
		redisURL, err := url.Parse(c.redisURL)
		if err != nil || redisURL.Hostname() == "" || (redisURL.Scheme != "redis" && redisURL.Scheme != "rediss") {
			return nil, noop, errors.New("Redis Agent queue requires AGENT_QUEUE_REDIS_URL or REDIS_URL using redis:// or rediss://")
		}
		options, err := redis.ParseURL(c.redisURL)
		if err != nil {
			return nil, noop, errors.New("invalid AGENT_QUEUE_REDIS_URL")
		}
		client := redis.NewClient(options)
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if err := client.Ping(ctx).Err(); err != nil {
			_ = client.Close()
			return nil, noop, errors.New("cannot connect or authenticate to Redis Agent queue")
		}
		return &redisAgentQueue{redis: client}, func() { _ = client.Close() }, nil
	case "rabbitmq":
		store, err := openRabbitAgentQueue(c.rabbitURL, c.rabbitStream)
		if err != nil {
			return nil, noop, err
		}
		return store, store.close, nil
	default:
		return nil, noop, errors.New("AGENT_QUEUE_DRIVER must be go, redis, or rabbitmq")
	}
}

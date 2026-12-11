package main

import (
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"regexp"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	agentQueueEnvelopeLimit  = 1 << 20
	agentQueueDefaultLimit   = 16
	agentQueueMaxLimit       = 64
	agentQueueRetention      = 24 * time.Hour
	agentQueueMaxEvents      = 256
	agentQueueMaxReceipts    = 512
	agentQueueStreamBytes    = 4 << 20
	agentQueueGlobalBytes    = 32 << 20
	agentQueueGlobalStreams  = 512
	agentQueueAccountStreams = 16
	agentQueueCredentialTTL  = 30 * time.Second
	agentQueueCredentialCap  = 512
)

var (
	agentQueueEventID = regexp.MustCompile(`^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$`)
	agentQueueCursor  = regexp.MustCompile(`^[1-9][0-9]{0,15}-[0-9]{1,10}$`)
)

type agentQueueAppendRequest struct {
	ID       string `json:"id"`
	Envelope []byte `json:"envelope"`
}

type agentQueueEntry struct {
	Cursor   string `json:"cursor"`
	ID       string `json:"id"`
	Envelope []byte `json:"envelope"`
}

type agentQueuePage struct {
	Entries []agentQueueEntry `json:"entries"`
	Cursor  string            `json:"cursor"`
	Gap     bool              `json:"gap"`
}

type agentQueueBackend interface {
	append(context.Context, agentQueueKeys, string, []byte) (string, error)
	read(context.Context, agentQueueKeys, string, int) (agentQueuePage, error)
}

func agentQueueHandler(store agentQueueBackend, verify func(context.Context, string) string) http.HandlerFunc {
	credentials := newAgentQueueCredentials(verify)
	return func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "private, no-store")
		if r.Method != http.MethodGet && r.Method != http.MethodPost {
			w.Header().Set("Allow", "GET, POST")
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		if store == nil {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		stream := r.Header.Get("X-Agent-Stream")
		if !isValidPubkeyHex(stream) || stream != strings.ToLower(stream) {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		subject := credentials.subject(r.Context(), r.Header.Get("Authorization"))
		if subject == "" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}

		keys := newAgentQueueKeys(subject, stream)
		switch r.Method {
		case http.MethodGet:
			after := r.URL.Query().Get("after")
			if after != "" && !agentQueueCursor.MatchString(after) {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			limit := agentQueueDefaultLimit
			if raw := r.URL.Query().Get("limit"); raw != "" {
				var err error
				limit, err = strconv.Atoi(raw)
				if err != nil || limit < 1 || limit > agentQueueMaxLimit {
					w.WriteHeader(http.StatusBadRequest)
					return
				}
			}
			page, err := store.read(r.Context(), keys, after, limit)
			if err != nil {
				w.WriteHeader(http.StatusServiceUnavailable)
				return
			}
			writeAgentQueueJSON(w, page)
		case http.MethodPost:
			controller := http.NewResponseController(w)
			if controller.SetReadDeadline(time.Now().Add(10*time.Second)) == nil {
				defer func() { _ = controller.SetReadDeadline(time.Time{}) }()
			}
			// The outer JSON contains a base64 encoding of the raw sync envelope.
			r.Body = http.MaxBytesReader(w, r.Body, int64(base64.StdEncoding.EncodedLen(agentQueueEnvelopeLimit)+128))
			decoder := json.NewDecoder(r.Body)
			decoder.DisallowUnknownFields()
			var request agentQueueAppendRequest
			if err := decoder.Decode(&request); err != nil {
				status := http.StatusBadRequest
				var tooLarge *http.MaxBytesError
				if errors.As(err, &tooLarge) {
					status = http.StatusRequestEntityTooLarge
				}
				w.WriteHeader(status)
				return
			}
			if len(request.Envelope) > agentQueueEnvelopeLimit {
				w.WriteHeader(http.StatusRequestEntityTooLarge)
				return
			}
			if decoder.Decode(new(json.RawMessage)) != io.EOF || !agentQueueEventID.MatchString(request.ID) {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			envelope, ok := canonicalAgentQueueEnvelope(request.Envelope)
			if !ok {
				w.WriteHeader(http.StatusBadRequest)
				return
			}
			cursor, err := store.append(r.Context(), keys, strings.ToLower(request.ID), envelope)
			switch {
			case err != nil:
				w.WriteHeader(http.StatusServiceUnavailable)
			case cursor == "":
				w.WriteHeader(http.StatusTooManyRequests)
			default:
				writeAgentQueueJSON(w, struct {
					Cursor string `json:"cursor"`
				}{cursor})
			}
		}
	}
}

func writeAgentQueueJSON(w http.ResponseWriter, value any) {
	w.Header().Set("Content-Type", "application/json")
	_ = json.NewEncoder(w).Encode(value)
}

// Decode and re-encode only the E2E envelope fields so no arbitrary metadata is stored.
func canonicalAgentQueueEnvelope(raw []byte) ([]byte, bool) {
	var envelope Envelope
	if json.Unmarshal(raw, &envelope) != nil || envelope.V != 1 ||
		!isValidPubkeyHex(envelope.To) || !isValidPubkeyHex(envelope.From) || envelope.To == envelope.From {
		return nil, false
	}
	nonce, nonceErr := base64.StdEncoding.DecodeString(envelope.Nonce)
	ciphertext, ciphertextErr := base64.StdEncoding.DecodeString(envelope.Ct)
	if nonceErr != nil || len(nonce) != 12 || ciphertextErr != nil || len(ciphertext) <= 16 {
		return nil, false
	}
	encoded, err := json.Marshal(envelope)
	return encoded, err == nil && len(encoded) <= agentQueueEnvelopeLimit
}

type agentQueueCredential struct {
	subject string
	expires time.Time
}

type agentQueueCredentials struct {
	verify  func(context.Context, string) string
	key     [32]byte
	mu      sync.Mutex
	entries map[[sha256.Size]byte]agentQueueCredential
}

func newAgentQueueCredentials(verify func(context.Context, string) string) *agentQueueCredentials {
	cache := &agentQueueCredentials{verify: verify, entries: make(map[[sha256.Size]byte]agentQueueCredential)}
	if _, err := rand.Read(cache.key[:]); err != nil {
		panic("could not initialize agent queue credential cache")
	}
	return cache
}

func (c *agentQueueCredentials) subject(ctx context.Context, authorization string) string {
	token, ok := strings.CutPrefix(authorization, "Bearer ")
	if !ok || token == "" || len(token) > 4096 {
		return ""
	}
	mac := hmac.New(sha256.New, c.key[:])
	_, _ = mac.Write([]byte(token))
	var digest [sha256.Size]byte
	copy(digest[:], mac.Sum(nil))
	now := time.Now()
	c.mu.Lock()
	cached := c.entries[digest]
	c.mu.Unlock()
	if now.Before(cached.expires) {
		return cached.subject
	}

	subject := c.verify(ctx, authorization)
	if subject == "" {
		return ""
	}
	expiry := now.Add(agentQueueCredentialTTL)
	c.mu.Lock()
	defer c.mu.Unlock()
	if len(c.entries) >= agentQueueCredentialCap {
		for id, entry := range c.entries {
			if !now.Before(entry.expires) {
				delete(c.entries, id)
			}
		}
		if len(c.entries) >= agentQueueCredentialCap {
			for id := range c.entries {
				delete(c.entries, id)
				break
			}
		}
	}
	c.entries[digest] = agentQueueCredential{subject: subject, expires: expiry}
	return subject
}

// The broker receives only a digest of the account and pairing capability.
type agentQueueKeys struct {
	account string
	member  string
}

func newAgentQueueKeys(subject, stream string) agentQueueKeys {
	accountHash := sha256.Sum256([]byte(subject))
	streamHash := sha256.Sum256([]byte(stream))
	account := hex.EncodeToString(accountHash[:])
	return agentQueueKeys{account: account, member: account + ":" + hex.EncodeToString(streamHash[:])}
}

package main

import (
	"context"
	"crypto/hmac"
	"crypto/sha1" // The coturn REST credential format uses HMAC-SHA1.
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/http"
	"strings"
	"time"
)

func verifyVoiceAccount(ctx context.Context, authorization string) bool {
	return rxAuthAccountSubject(ctx, authorization) != ""
}

func rxAuthAccountSubject(ctx context.Context, authorization string) string {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://auth.rxlab.app/api/oauth/userinfo", nil)
	if err != nil {
		return ""
	}
	req.Header.Set("Authorization", authorization)
	client := http.Client{Timeout: 4 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}
	res, err := client.Do(req)
	if err != nil {
		return ""
	}
	defer res.Body.Close()
	var account struct {
		Subject string `json:"sub"`
	}
	if res.StatusCode != http.StatusOK || json.NewDecoder(res.Body).Decode(&account) != nil {
		return ""
	}
	return account.Subject
}

func voiceTurnHandler(secret, urls string, verify func(context.Context, string) bool) http.HandlerFunc {
	return func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Cache-Control", "no-store")
		if r.Method != http.MethodPost {
			w.WriteHeader(http.StatusMethodNotAllowed)
			return
		}
		if secret == "" || urls == "" {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		auth := r.Header.Get("Authorization")
		if !strings.HasPrefix(auth, "Bearer ") || !verify(r.Context(), auth) {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		var body struct {
			CallID string `json:"callID"`
		}
		if json.NewDecoder(http.MaxBytesReader(w, r.Body, 1024)).Decode(&body) != nil {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		raw, err := hex.DecodeString(strings.ReplaceAll(body.CallID, "-", ""))
		if err != nil || len(raw) != 16 || len(body.CallID) != 36 {
			w.WriteHeader(http.StatusBadRequest)
			return
		}
		servers := strings.FieldsFunc(urls, func(c rune) bool { return c == ',' || c == ' ' })
		if len(servers) == 0 {
			w.WriteHeader(http.StatusServiceUnavailable)
			return
		}
		for _, server := range servers {
			if !strings.HasPrefix(server, "turn:") && !strings.HasPrefix(server, "turns:") {
				w.WriteHeader(http.StatusServiceUnavailable)
				return
			}
		}
		expiry := time.Now().Add(15 * time.Minute).Unix()
		username := fmt.Sprintf("%d:%x", expiry, raw)
		mac := hmac.New(sha1.New, []byte(secret))
		mac.Write([]byte(username))
		w.Header().Set("Content-Type", "application/json")
		json.NewEncoder(w).Encode(map[string]any{"urls": servers, "username": username, "credential": base64.StdEncoding.EncodeToString(mac.Sum(nil)), "expiresAt": expiry})
	}
}

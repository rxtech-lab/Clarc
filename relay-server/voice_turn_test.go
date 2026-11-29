package main

import (
	"context"
	"crypto/hmac"
	"crypto/sha1"
	"encoding/base64"
	"encoding/json"
	"net/http/httptest"
	"strings"
	"testing"
	"time"
)

func TestVoiceTURNBindsShortLivedCredentialToCall(t *testing.T) {
	secret := "test-secret"
	handler := voiceTurnHandler(secret, "turn:relay.test:3478,turns:relay.test:5349", func(_ context.Context, auth string) bool { return auth == "Bearer test" })
	const id = "A7081101-89B5-443E-BF50-82996C539201"
	request := func(bearer string) *httptest.ResponseRecorder {
		req := httptest.NewRequest("POST", "/voice/turn", strings.NewReader(`{"callID":"`+id+`"}`))
		req.Header.Set("Authorization", bearer)
		res := httptest.NewRecorder()
		handler(res, req)
		return res
	}
	if request("Bearer unauthorized").Code != 401 {
		t.Fatal("credential issued without authentication")
	}
	res := request("Bearer test")
	var value struct {
		URLs                 []string
		Username, Credential string
		ExpiresAt            int64
	}
	if res.Code != 200 || json.Unmarshal(res.Body.Bytes(), &value) != nil {
		t.Fatal("missing credential")
	}
	lifetime := time.Until(time.Unix(value.ExpiresAt, 0))
	if lifetime < 14*time.Minute || lifetime > 15*time.Minute || len(value.URLs) != 2 || !strings.HasSuffix(value.Username, ":a708110189b5443ebf5082996c539201") {
		t.Fatal("invalid credential scope")
	}
	mac := hmac.New(sha1.New, []byte(secret))
	mac.Write([]byte(value.Username))
	if base64.StdEncoding.EncodeToString(mac.Sum(nil)) != value.Credential {
		t.Fatal("invalid TURN signature")
	}
}

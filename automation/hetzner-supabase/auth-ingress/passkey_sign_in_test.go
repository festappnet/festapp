package main

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
)

func TestPasskeySignInRestrictsAssertionToReservedClientOrigin(t *testing.T) {
	const webOrigin = "https://app.example"
	const androidClient = "8:android:" + webOrigin
	const iosClient = "8:ios:" + webOrigin
	const iosOrigin = "https://rp.example"
	androidOrigin := androidPasskeyOriginPrefix + base64.RawURLEncoding.EncodeToString(make([]byte, 32))
	otherOrigin := androidPasskeyOriginPrefix + base64.RawURLEncoding.EncodeToString(bytes.Repeat([]byte{1}, 32))
	for _, tc := range []struct {
		name, client, platform, assertionOrigin string
		allowProvider, noUserVerification       bool
	}{
		{"registered Android signature", androidClient, "android", androidOrigin, true, false},
		{"wrong Android signature", androidClient, "android", otherOrigin, false, false},
		{"web assertion on Android channel", androidClient, "android", webOrigin, false, false},
		{"unprovisioned Android client", "9:android:" + webOrigin, "android", androidOrigin, false, false},
		{"web assertion on web channel", "8:web:" + webOrigin, "web", webOrigin, true, false},
		{"unverified assertion leaves challenge available", "8:web:" + webOrigin, "web", webOrigin, false, true},
		{"Android assertion on web channel", "8:web:" + webOrigin, "web", androidOrigin, false, false},
		{"iOS relying-party assertion", iosClient, "ios", iosOrigin, true, false},
		{"iOS callback cannot replace relying-party origin", iosClient, "ios", webOrigin, false, false},
		{"iOS assertion on web channel", "8:web:" + webOrigin, "web", iosOrigin, false, false},
		{"unprovisioned iOS client", "9:ios:" + webOrigin, "ios", iosOrigin, false, false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			provider := make(chan struct{}, 1)
			server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				switch r.URL.Path {
				case "/rest/v1/rpc/reserve_passkey_sign_in_v1":
					if tc.noUserVerification {
						t.Error("unverified assertion reserved the challenge")
					}
					json.NewEncoder(w).Encode(map[string]any{"organization": 8, "redirectUri": webOrigin + "/app/google-auth", "platform": tc.platform, "clientId": tc.client})
				case "/passkeys/authentication/verify":
					provider <- struct{}{}
					w.WriteHeader(http.StatusBadRequest)
				default:
					t.Errorf("unexpected request: %s", r.URL.Path)
					w.WriteHeader(http.StatusNotFound)
				}
			}))
			defer server.Close()
			policy, err := url.Parse(server.URL)
			if err != nil {
				t.Fatal(err)
			}
			store := newChannelStore(policy, "test-token")
			store.providerAuth = server.URL
			store.androidPasskeyOrigins = map[string]string{androidClient: androidOrigin}
			store.iosPasskeyOrigins = map[string]string{iosClient: iosOrigin}
			clientData, _ := json.Marshal(map[string]string{"type": "webauthn.get", "challenge": "dGVzdA", "origin": tc.assertionOrigin})
			authenticatorData := make([]byte, 37)
			authenticatorData[32] = 0x01 // User present.
			if !tc.noUserVerification {
				authenticatorData[32] |= 0x04
			}
			body, _ := json.Marshal(map[string]any{
				"challengeId": "f253ba52-7530-44d0-917e-921be85b9737",
				"credential": map[string]any{
					"type": "public-key", "id": "dGVzdA", "rawId": "dGVzdA",
					"response": map[string]string{
						"clientDataJSON":    base64.RawURLEncoding.EncodeToString(clientData),
						"authenticatorData": base64.RawURLEncoding.EncodeToString(authenticatorData),
						"signature":         "dGVzdA",
					},
				},
			})
			request := httptest.NewRequest(http.MethodPost, verifyPasskeySignInRoute, bytes.NewReader(body))
			response := httptest.NewRecorder()
			store.verifyPasskeySignIn(response, request, webOrigin)
			if tc.noUserVerification && !strings.Contains(response.Body.String(), "webauthn_user_verification_required") {
				t.Fatalf("expected user-verification error, got %s", response.Body)
			}
			if reachedProvider := len(provider) != 0; reachedProvider != tc.allowProvider {
				t.Fatalf("provider reached: %v, response: %s", reachedProvider, response.Body)
			}
		})
	}
}

func TestParseAndroidPasskeyOrigins(t *testing.T) {
	const client = "8:android:https://app.example"
	origin := androidPasskeyOriginPrefix + base64.RawURLEncoding.EncodeToString(make([]byte, 32))
	valid, _ := json.Marshal(map[string]string{client: origin})
	origins, err := parseAndroidPasskeyOrigins(string(valid))
	if err != nil || origins[client] != origin {
		t.Fatalf("valid Android origin rejected: %v", err)
	}
	for _, candidate := range []string{
		strings.Replace(string(valid), ":android:", ":web:", 1),
		strings.Replace(string(valid), "https://", "http://", 1),
		strings.Replace(string(valid), origin, origin+"=", 1),
	} {
		if _, err := parseAndroidPasskeyOrigins(candidate); err == nil {
			t.Fatalf("accepted invalid Android origin: %s", candidate)
		}
	}
}

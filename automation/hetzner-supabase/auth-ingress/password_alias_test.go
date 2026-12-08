package main

import (
	"encoding/json"
	"io"
	"net/http"
	"net/http/httptest"
	"net/http/httputil"
	"net/url"
	"strings"
	"testing"
)

func TestPasswordGrantAlias(t *testing.T) {
	const uid = "3701bf94-2c2e-4892-a0dc-5f133013df4c"
	const original = "7+sample@gmail.com"
	const stored = "7+sam.ple@gmail.com"
	const validBody = `{"email":"7+sample@gmail.com","password":"fixture-password","gotrue_meta_security":{"captcha_token":"fixture-captcha"}}`
	for _, tc := range []struct {
		name, path, body, contentType, upstreamEmail string
		lookup, grant, status, upstreamStatus        int
		lookupReply, responseUUID                    string
	}{
		{"alias", "/token?grant_type=password", validBody, "application/json", stored, 1, 1, 200, 200, "match", uid},
		{"trailing slash", "/token/?grant_type=password", validBody, "application/json", stored, 1, 1, 200, 200, "match", uid},
		{"unknown target", "/token?grant_type=password", validBody, "application/json", original, 1, 1, 400, 400, "null", ""},
		{"policy error fallback", "/token?grant_type=password", validBody, "application/json", original, 1, 1, 400, 400, "error", ""},
		{"provider rate limit", "/token?grant_type=password", validBody, "application/json", stored, 1, 1, 429, 429, "match", ""},
		{"UUID changed", "/token?grant_type=password", validBody, "application/json", stored, 1, 1, 502, 200, "match", "changed"},
		{"duplicate query", "/token?grant_type=password&grant_type=refresh_token", validBody, "application/json", "", 0, 0, 400, 0, "", ""},
		{"duplicate JSON", "/token?grant_type=password", `{"email":"a","EMAIL":"b"}`, "application/json", "", 0, 0, 400, 0, "", ""},
		{"large body", "/token?grant_type=password", strings.Repeat("x", maxAuthBody+1), "application/json", "", 0, 0, 413, 0, "", ""},
		{"form body", "/token?grant_type=password", "email=fixture", "application/x-www-form-urlencoded", "", 0, 0, 400, 0, "", ""},
		{"phone", "/token?grant_type=password", `{"phone":"5550100"}`, "application/json", "", 0, 1, 400, 400, "", ""},
		{"refresh", "/token?grant_type=refresh_token", validBody, "application/json", original, 0, 1, 400, 400, "", ""},
		{"noncanonical org", "/token?grant_type=password", `{"email":"07+a+b@gmail.com"}`, "application/json", "07+a+b@gmail.com", 0, 1, 400, 400, "", ""},
		{"plus intact", "/token?grant_type=password", `{"email":"7+sample+1@gmail.com"}`, "application/json", "7+sample+1@gmail.com", 1, 1, 400, 400, "null", ""},
		{"no public signup", "/signup/", "{}", "application/json", "", 0, 0, 403, 0, "", ""},
		{"no OTP signup", "/otp", `{"email":"ordinary@example.com"}`, "application/json", "", 0, 0, 403, 0, "", ""},
		{"existing OTP", "/otp", `{"email":"ordinary@example.com","create_user":false}`, "application/json", "ordinary@example.com", 0, 1, 200, 200, "", uid},
		{"no email change verification", "/verify", `{"TYPE":"email_change"}`, "application/json", "", 0, 0, 403, 0, "", ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			lookups, grants := 0, 0
			upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path == "/rest/v1/rpc/resolve_password_sign_in_alias_v1" {
					lookups++
					var params map[string]any
					_ = json.NewDecoder(r.Body).Decode(&params)
					if r.Header.Get("Authorization") != "Bearer fixture-service-token" || len(params) != 2 ||
						params["p_organization"] != float64(7) ||
						params["p_email"] != strings.TrimPrefix(original, "7+") && params["p_email"] != "sample+1@gmail.com" {
						t.Error("policy receives only organization and input address")
					}
					switch tc.lookupReply {
					case "match":
						_ = json.NewEncoder(w).Encode(map[string]string{"userId": uid, "authEmail": stored})
					case "error":
						w.WriteHeader(503)
					default:
						_, _ = io.WriteString(w, "null")
					}
					return
				}
				grants++
				var body struct {
					Email    string
					Password string
					Meta     map[string]string `json:"gotrue_meta_security"`
				}
				_ = json.NewDecoder(r.Body).Decode(&body)
				if body.Email != tc.upstreamEmail || r.Header.Get("X-Festapp-Client-IP") != "192.0.2.42" {
					t.Error("upstream address or source changed unexpectedly")
				}
				if tc.body == validBody && (body.Password != "fixture-password" || body.Meta["captcha_token"] != "fixture-captcha") {
					t.Error("grant payload metadata was dropped")
				}
				w.Header().Set("X-RateLimit-Remaining", "1")
				w.Header().Set("Access-Control-Allow-Origin", "https://app.example")
				w.WriteHeader(tc.upstreamStatus)
				_, _ = io.WriteString(w, `{"user":{"id":"`+tc.responseUUID+`"},"access_token":"fixture-token"}`)
			}))
			defer upstream.Close()
			target, _ := url.Parse(upstream.URL)
			store := newChannelStore(target, "fixture-service-token")
			proxy := httputil.NewSingleHostReverseProxy(target)
			proxy.ModifyResponse = verifyPasswordAliasResponse
			proxy.ErrorHandler = func(w http.ResponseWriter, r *http.Request, err error) { w.WriteHeader(502) }
			handler := webAuthnAdmission(store.protectPublicAuth(proxy))
			req := httptest.NewRequest(http.MethodPost, publicAuthPrefix+tc.path, strings.NewReader(tc.body))
			req.Header.Set("Content-Type", tc.contentType)
			req.Header.Set("X-Festapp-Client-IP", "192.0.2.42")
			recorder := httptest.NewRecorder()
			handler.ServeHTTP(recorder, req)
			if recorder.Code != tc.status || lookups != tc.lookup || grants != tc.grant {
				t.Fatalf("status/lookup/grant = %d/%d/%d, expected %d/%d/%d", recorder.Code, lookups, grants, tc.status, tc.lookup, tc.grant)
			}
			if recorder.Code == 502 && strings.Contains(recorder.Body.String(), "fixture-token") {
				t.Fatal("sent a session for the wrong subject")
			}
			if tc.grant == 1 && tc.status != 502 && (recorder.Header().Get("X-RateLimit-Remaining") != "1" ||
				recorder.Header().Get("Access-Control-Allow-Origin") != "https://app.example") {
				t.Fatal("lost upstream headers")
			}
		})
	}
}

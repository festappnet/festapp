package main

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"mime"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

type passwordAliasSubject struct{ userID string }

type passwordAliasCapacity struct {
	sync.Mutex
	window time.Time
	calls  int
}

// Bound the capacity spent on lookup independently of GoTrue's password quota.
// Exhaustion preserves the original exact password request.
func (budget *passwordAliasCapacity) take() bool {
	budget.Lock()
	defer budget.Unlock()
	now := time.Now()
	if now.Sub(budget.window) >= time.Second {
		budget.window = now
		budget.calls = 0
	}
	if budget.calls >= 24 {
		return false
	}
	budget.calls++
	return true
}

var aliasLookupCapacity passwordAliasCapacity

// Read one unambiguous JSON object. Preserve the request bytes for passthrough.
func authJSONObject(w http.ResponseWriter, r *http.Request) (map[string]json.RawMessage, bool) {
	mediaType, _, err := mime.ParseMediaType(r.Header.Get("Content-Type"))
	if err != nil || mediaType != "application/json" || r.Header.Get("Content-Encoding") != "" || r.Body == nil {
		authError(w, http.StatusBadRequest, "invalid_auth_body")
		return nil, false
	}
	bounded := http.MaxBytesReader(w, r.Body, maxAuthBody)
	data, err := io.ReadAll(bounded)
	bounded.Close()
	if err != nil {
		authError(w, http.StatusRequestEntityTooLarge, "invalid_auth_body_size")
		return nil, false
	}
	r.Body = io.NopCloser(bytes.NewReader(data))
	decoder := json.NewDecoder(bytes.NewReader(data))
	open, err := decoder.Token()
	if err != nil || open != json.Delim('{') {
		authError(w, http.StatusBadRequest, "invalid_auth_body")
		return nil, false
	}
	fields := make(map[string]json.RawMessage)
	folded := make(map[string]bool)
	for decoder.More() {
		token, err := decoder.Token()
		key, ok := token.(string)
		canonical := strings.ToUpper(key)
		var value json.RawMessage
		if err != nil || !ok || folded[canonical] || decoder.Decode(&value) != nil {
			authError(w, http.StatusBadRequest, "invalid_auth_body")
			return nil, false
		}
		folded[canonical] = true
		fields[key] = value
	}
	if _, err := decoder.Token(); err != nil {
		authError(w, http.StatusBadRequest, "invalid_auth_body")
		return nil, false
	}
	if _, err := decoder.Token(); err != io.EOF {
		authError(w, http.StatusBadRequest, "invalid_auth_body")
		return nil, false
	}
	return fields, true
}

func (store *channelStore) passwordGrant(w http.ResponseWriter, r *http.Request, next http.Handler) {
	query, err := url.ParseQuery(r.URL.RawQuery)
	if err != nil || len(query["grant_type"]) > 1 {
		authError(w, http.StatusBadRequest, "invalid_auth_query")
		return
	}
	if query.Get("grant_type") != "password" {
		next.ServeHTTP(w, r)
		return
	}
	fields, ok := authJSONObject(w, r)
	if !ok {
		return
	}
	var email string
	if fields["phone"] != nil || json.Unmarshal(fields["email"], &email) != nil {
		next.ServeHTTP(w, r)
		return
	}
	for key := range fields {
		if strings.EqualFold(key, "phone") {
			next.ServeHTTP(w, r)
			return
		}
	}
	prefix, rawEmail, found := strings.Cut(email, "+")
	org, err := strconv.ParseInt(prefix, 10, 64)
	_, sourceErr := netip.ParseAddr(r.Header.Get("X-Festapp-Client-IP"))
	if !found || err != nil || org <= 0 || strconv.FormatInt(org, 10) != prefix ||
		len(email) > 254 || !strings.Contains(rawEmail, "@") ||
		sourceErr != nil || !aliasLookupCapacity.take() {
		next.ServeHTTP(w, r)
		return
	}
	ctx, cancel := context.WithTimeout(r.Context(), 750*time.Millisecond)
	defer cancel()
	var target struct {
		UserID    string `json:"userId"`
		AuthEmail string `json:"authEmail"`
	}
	if err := store.rpc(ctx, "resolve_password_sign_in_alias_v1", store.token,
		map[string]any{"p_organization": org, "p_email": rawEmail}, &target); err != nil ||
		!uuidText.MatchString(target.UserID) || !strings.HasPrefix(target.AuthEmail, prefix+"+") {
		next.ServeHTTP(w, r)
		return
	}
	fields["email"], _ = json.Marshal(target.AuthEmail)
	body, _ := json.Marshal(fields)
	r.Body = io.NopCloser(bytes.NewReader(body))
	r.ContentLength = int64(len(body))
	r.Header.Del("Content-Length")
	// Let Go's transport own compression so ModifyResponse can inspect JSON.
	r.Header.Del("Accept-Encoding")
	next.ServeHTTP(w, r.WithContext(context.WithValue(r.Context(), passwordAliasSubject{}, target.UserID)))
}

func verifyPasswordAliasResponse(response *http.Response) error {
	expected, _ := response.Request.Context().Value(passwordAliasSubject{}).(string)
	if expected == "" || response.StatusCode < 200 || response.StatusCode >= 300 {
		return nil
	}
	defer response.Body.Close()
	const maxTokenResponse = 1024 * 1024
	body, err := io.ReadAll(io.LimitReader(response.Body, maxTokenResponse+1))
	var result struct {
		User struct {
			ID string `json:"id"`
		} `json:"user"`
	}
	if err != nil || len(body) > maxTokenResponse || json.Unmarshal(body, &result) != nil || result.User.ID != expected {
		return errors.New("password grant subject could not be verified")
	}
	response.Body = io.NopCloser(bytes.NewReader(body))
	return nil
}

package main

import (
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"net/http"
)

const recoverPasskeyRoute = publicAuthPrefix + "/festapp/passkey/registration/recover"

// A recovery token can mint only a held session, never a refreshable login.
// Keep the provider challenge, account identity and lease secret server-side.
func (store *channelStore) recoverPasskey(w http.ResponseWriter, r *http.Request, origin string) {
	setRegistrationHeaders(w, origin)
	var input struct {
		Organization int64  `json:"organization"`
		Token        string `json:"token"`
	}
	if !readRegistrationBody(w, r, &input) {
		return
	}
	deny := func() { authError(w, http.StatusForbidden, "recovery_unavailable") }
	if input.Organization <= 0 || !opaqueCode.MatchString(input.Token) {
		deny()
		return
	}
	var secret [32]byte
	rand.Read(secret[:])
	code := base64.RawURLEncoding.EncodeToString(secret[:])
	hash := func(value string) string { s := sha256.Sum256([]byte(value)); return hex.EncodeToString(s[:]) }
	var lease struct {
		Owner  string `json:"owner"`
		Email  string `json:"email"`
		UserID string `json:"userId"`
	}
	if store.rpc(r.Context(), "reserve_passkey_recovery_v1", store.token, map[string]any{
		"p_organization": input.Organization, "p_origin": origin, "p_hash": hash(input.Token), "p_next_hash": hash(code),
	}, &lease) != nil || lease.Email == "" || !uuidText.MatchString(lease.Owner) || !uuidText.MatchString(lease.UserID) {
		deny()
		return
	}
	// An interrupted exchange leaves the short lease in place until expiry.
	internal := r.Clone(r.Context())
	internal.Header.Set("Authorization", "Bearer "+store.token)
	status, body := store.providerPOST(internal, "/admin/generate_link", map[string]string{"type": "recovery", "email": lease.Email})
	var link struct {
		ID   string `json:"id"`
		Hash string `json:"hashed_token"`
	}
	if status != http.StatusOK || json.Unmarshal(body, &link) != nil || link.ID != lease.UserID || link.Hash == "" {
		deny()
		return
	}
	internal.Header.Del("Authorization")
	status, body = store.providerPOST(internal, "/verify", map[string]string{"type": "recovery", "token_hash": link.Hash})
	var session passkeySession
	if status != http.StatusOK || json.Unmarshal(body, &session) != nil || session.AccessToken == "" {
		deny()
		return
	}
	var bound bool
	if store.rpc(r.Context(), "bind_passkey_recovery_v1", session.AccessToken, map[string]string{
		"p_owner": lease.Owner, "p_hash": hash(code),
	}, &bound) != nil || !bound {
		store.revokeUndeliveredPasskeySession(r, session.AccessToken)
		deny()
		return
	}
	w.Header().Set("Content-Type", "application/json")
	if err := json.NewEncoder(w).Encode(map[string]string{"token": session.AccessToken, "recoveryCode": code}); err != nil {
		store.revokeUndeliveredPasskeySession(r, session.AccessToken)
	}
}

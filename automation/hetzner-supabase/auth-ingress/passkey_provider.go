package main

import (
	"encoding/json"
	"net/http"
	"strings"
)

const avPasskeyOrganization int64 = 8
const avPasskeyRP = "app.absolventskyvelehrad.cz"
const primaryPasskeyRP = "vstupenky.online"

func (store *channelStore) avPasskeyOrigin(origin string) bool {
	return (store.avPasskeyAuth != "" || store.passkeyBrokerToken != "") &&
		(origin == "https://"+avPasskeyRP || origin == "https://mail.absolventskyvelehrad.cz")
}

// Callers have already checked the channel policy or the registration receipt.
// The broker is the sole owner of the verified relying party context.
func (store *channelStore) passkeyProviderPOST(r *http.Request, organization int64, origin, path string, payload any) (int, []byte) {
	if store.avPasskeyAuth == "" && store.passkeyBrokerToken == "" {
		return store.providerPOST(r, path, payload)
	}
	isAVOrganization := organization == avPasskeyOrganization
	if isAVOrganization != store.avPasskeyOrigin(origin) {
		return 0, nil
	}

	expectedRP, upstream, brokerRP := primaryPasskeyRP, store.providerAuth, ""
	if isAVOrganization {
		expectedRP = avPasskeyRP
	}
	if store.passkeyBrokerToken != "" {
		brokerRP = expectedRP
	} else if isAVOrganization {
		upstream = store.avPasskeyAuth
	} else {
		return store.providerPOST(r, path, payload)
	}
	status, body := store.providerRequestAt(r, upstream, http.MethodPost, path, payload, brokerRP)
	if status != http.StatusOK || !strings.HasSuffix(path, "/options") {
		return status, body
	}
	var response struct {
		Options struct {
			AuthenticationRP string `json:"rpId"`
			RegistrationRP   struct {
				ID string `json:"id"`
			} `json:"rp"`
		} `json:"options"`
	}
	if json.Unmarshal(body, &response) != nil {
		return 0, nil
	}
	if path == "/passkeys/registration/options" {
		if response.Options.RegistrationRP.ID != expectedRP {
			return 0, nil
		}
	} else if response.Options.AuthenticationRP != expectedRP {
		return 0, nil
	}
	return status, body
}

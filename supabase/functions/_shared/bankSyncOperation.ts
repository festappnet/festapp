import { beginBankSyncObservation } from "./bankSyncObservation.ts";
import {
  bankSyncErrorCode,
  bankSyncRemote as remote,
  BankSyncRemoteError,
} from "./bankSyncRemote.ts";
import { bankSyncHash as hash } from "./bankSyncToken.ts";
import { supabaseAdmin } from "../_shared/supabaseUtil.ts";
export async function runBankSyncOperation(
  input: Record<string, any>,
  fingerprint: string,
) {
  const instanceId = Deno.env.get("BANKSYNC_INSTANCE_ID") ?? "";
  const origin = Deno.env.get("BANKSYNC_API_URL") ?? "";
  const adminKey = Deno.env.get("BANKSYNC_TENANT_ADMIN_KEY") ?? "";
  if (!instanceId || !origin.startsWith("https://") || !adminKey) {
    throw new Error("management_not_configured");
  }
  const { data: context, error: claimError } = await supabaseAdmin.rpc(
    "claim_bank_sync_operation",
    { p_id: input.operation_id },
  );
  if (claimError) throw new Error("operation_busy");
  async function rpc(name: string, params: Record<string, unknown>) {
    const { data, error } = await supabaseAdmin.rpc(name, params).abortSignal(
      AbortSignal.timeout(10_000),
    );
    if (error) throw new Error("operation_database_failed");
    return data;
  }
  let observationId: string | null = null;
  try {
    if (context.connection_id) {
      observationId = await beginBankSyncObservation(context.connection_id);
    }
    let result;
    if (input.operation === "create") {
      if (
        ![
          "FIO",
          "AIRBANK",
          "CSOB",
          "MONETA",
          "CREDITAS",
          "RAIFFEISENBANK",
          "UNICREDIT",
          "CSAS",
        ].includes(context.provider) ||
        (input.mode === "api" && context.provider !== "FIO")
      ) {
        throw new Error("unsupported_bank_capability");
      }
      // A remote account is paused and tokenless until mapping and subscription
      // survive local commit. POST retry uses one durable operation identity.
      const account = await remote("/bank-accounts", "POST", {
        account_number: context.account_number,
        account_type: context.provider,
        label: context.title,
        owner_app_id: "festapp",
        ingest_mode: input.mode,
        ingest_enabled: false,
      }, input.operation_id);
      const subscriptions = await remote(
        `/subscriptions?bank_account_id=${account.id}`,
      );
      if (
        !Array.isArray(subscriptions) ||
        !subscriptions.some((s) => s.consumer_app_id === "festapp")
      ) {
        throw new Error("owner_subscription_missing");
      }
      const connectionId = await rpc("save_bank_sync_connection", {
        p_operation_id: input.operation_id,
        p_instance_id: instanceId,
        p_remote_id: String(account.id),
        p_pairing_code: account.pairing_code,
        p_mode: input.mode,
      });
      await rpc("activate_bank_sync_connection", {
        p_connection_id: connectionId,
        p_manifest_sha256: fingerprint,
      });
      await remote(`/bank-accounts/${account.id}/ingest-state`, "PUT", {
        enabled: true,
      });
      result = {
        state: "connected",
        receiving_address: `${account.pairing_code}@banksync.festapp.net`,
      };
    } else {
      if (
        !context.remote_id || !/^[0-9]+$/.test(context.remote_id) ||
        !context.barrier
      ) throw new Error("canonical_connection_required");
      const path = `/bank-accounts/${context.remote_id}`;
      if (input.operation === "update_details") {
        await remote(path, "PUT", { label: context.title ?? "" });
        const stored = await remote(path);
        if (stored.label !== (context.title ?? "")) {
          throw new Error("account_details_not_verified");
        }
        result = { details_saved: true };
      } else if (input.operation === "set_token") {
        // A timeout is reconciled by the full credential digest, not its prefix.
        const proof = await remote(`${path}/ingest-state`);
        if (proof.api_token_hash !== await hash(input.token)) {
          await remote(`${path}/fio-token`, "PUT", { fetch_enabled: false });
          await remote(`${path}/fio-token`, "PUT", {
            fio_api_token: input.token,
            fetch_enabled: false,
            ingest_mode: "api",
          });
        }
        // Persisted digest must match before the UI is allowed to report storage success.
        const stored = await remote(`${path}/ingest-state`);
        if (stored.api_token_hash !== await hash(input.token)) {
          throw new Error("token_storage_not_verified");
        }
        // A replacement token also resumes a previously expired/suspended account.
        await remote(`${path}/ingest-state`, "PUT", { enabled: true });
        // Fio recovery requires polling enabled before it can bootstrap a new
        // credential from a bounded statement and establish its own cursor.
        await remote(`${path}/fio-token`, "PUT", {
          fetch_enabled: true,
          ingest_mode: "api",
        });
        let verificationError: string | null = null;
        let syncPending = false;
        try {
          const pull = await remote(`${path}/fio-sync`, "POST", {});
          // A completed periods import can defer cursor initialization. Its
          // statement already verified the token and the receiving account.
          syncPending = pull.deferred === true &&
            (pull.api_backfill_done !== true || !pull.api_last_success_at);
          if (!syncPending) {
            await rpc("record_bank_sync_pull", {
              p_id: context.connection_id,
              p_observation_id: observationId,
              p_success_at: pull.api_last_success_at,
              p_error: null,
            });
          }
        } catch (error) {
          if (
            error instanceof BankSyncRemoteError &&
            error.retryAfterSeconds !== null
          ) {
            syncPending = true;
          } else {
            // The token is stored and polling will retry, including when
            // authorization happens later in Fio.
            verificationError = bankSyncErrorCode(error);
            await rpc("record_bank_sync_pull", {
              p_id: context.connection_id,
              p_observation_id: observationId,
              p_success_at: null,
              p_error: verificationError,
            });
          }
        }
        await rpc("update_bank_sync_connection_metadata", {
          p_id: context.connection_id,
          p_observation_id: observationId,
          p_pairing_code: null,
          p_expiry: input.expiry ?? null,
          p_mode: "api",
          p_state: verificationError ? "degraded" : "connected",
        });
        result = {
          state: verificationError ? "degraded" : "connected",
          token_saved: true,
          ...(syncPending ? { sync_pending: true } : {}),
          ...(verificationError
            ? { verification_error: verificationError }
            : {}),
        };
      } else if (input.operation === "rotate_pairing") {
        let account = await remote(path);
        if (account.pairing_code === context.request.expected_pairing) {
          account = await remote(`${path}/regenerate-pairing`, "POST", {});
        }
        await rpc("update_bank_sync_connection_metadata", {
          p_id: context.connection_id,
          p_observation_id: observationId,
          p_pairing_code: account.pairing_code,
          p_expiry: null,
          p_state: context.state,
        });
        result = {
          receiving_address: `${account.pairing_code}@banksync.festapp.net`,
        };
      } else if (input.operation === "resume") {
        await remote(`${path}/ingest-state`, "PUT", { enabled: true });
        const ingress = await remote(`${path}/ingest-state`);
        if (!ingress.ingest_enabled) throw new Error("sync_state_not_verified");
        let verificationError: string | null = null;
        let syncPending = false;
        if (context.mode === "api") {
          await remote(`${path}/fio-token`, "PUT", {
            fetch_enabled: true,
            ingest_mode: "api",
          });
          const account = await remote(path);
          if (!account.api_fetch_enabled) {
            throw new Error("sync_state_not_verified");
          }
          try {
            const pull = await remote(`${path}/fio-sync`, "POST", {});
            syncPending = pull.deferred === true;
            if (!syncPending) {
              await rpc("record_bank_sync_pull", {
                p_id: context.connection_id,
                p_observation_id: observationId,
                p_success_at: pull.api_last_success_at,
                p_error: null,
              });
            }
          } catch (error) {
            if (
              error instanceof BankSyncRemoteError &&
              error.retryAfterSeconds !== null
            ) {
              syncPending = true;
            } else {
              verificationError = bankSyncErrorCode(error);
              await rpc("record_bank_sync_pull", {
                p_id: context.connection_id,
                p_observation_id: observationId,
                p_success_at: null,
                p_error: verificationError,
              });
            }
          }
        }
        const state =
          verificationError || (syncPending && context.state === "degraded")
            ? "degraded"
            : "connected";
        await rpc("update_bank_sync_connection_metadata", {
          p_id: context.connection_id,
          p_observation_id: observationId,
          p_pairing_code: null,
          p_expiry: null,
          p_state: state,
        });
        result = {
          state,
          sync_enabled: true,
          ...(syncPending ? { sync_pending: true } : {}),
          ...(verificationError
            ? { verification_error: verificationError }
            : {}),
        };
      } else if (input.operation === "suspend") {
        await remote(`${path}/ingest-state`, "PUT", { enabled: false });
        if (context.mode === "api") {
          await remote(`${path}/fio-token`, "PUT", { fetch_enabled: false });
        }
        const ingress = await remote(`${path}/ingest-state`);
        if (ingress.ingest_enabled) throw new Error("sync_state_not_verified");
        if (context.mode === "api" && (await remote(path)).api_fetch_enabled) {
          throw new Error("sync_state_not_verified");
        }
        await rpc("update_bank_sync_connection_metadata", {
          p_id: context.connection_id,
          p_observation_id: observationId,
          p_pairing_code: null,
          p_expiry: null,
          p_state: "suspended",
        });
        result = { state: "suspended" };
      } else {
        result = await remote(`${path}/fio-sync`, "POST", {});
        await rpc("record_bank_sync_pull", {
          p_id: context.connection_id,
          p_observation_id: observationId,
          p_success_at: result.api_last_success_at,
          p_error: null,
        });
      }
    }
    if (
      context.connection_id &&
      ["resume", "suspend", "set_token"].includes(input.operation)
    ) {
      await rpc("reset_bank_sync_control_health", {
        p_connection_id: context.connection_id,
      });
    }
    await rpc("complete_bank_sync_operation", {
      p_id: input.operation_id,
      p_state: "completed",
      p_result: result,
      p_lease_token: context.lease_token,
    });
    return result;
  } catch (error) {
    const code = bankSyncErrorCode(error);
    if (context.connection_id && observationId !== null) {
      await supabaseAdmin.rpc("record_bank_sync_pull", {
        p_id: context.connection_id,
        p_observation_id: observationId,
        p_success_at: null,
        p_error: code,
      });
    }
    await supabaseAdmin.rpc("complete_bank_sync_operation", {
      p_id: input.operation_id,
      p_state: "uncertain",
      p_result: null,
      p_lease_token: context.lease_token,
    });
    throw error;
  }
}

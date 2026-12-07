type JsonObject = Record<string, unknown>;

type ServiceAccount = {
  project_id: string;
  private_key: string;
  client_email: string;
};

type PushJob = {
  attempt: number;
  title: string;
  body: string | null;
  user_id: string | null;
  store_id: string | null;
  target_role: string | null;
  type: string;
  data: JsonObject | null;
  finished_tokens: string[];
};

type DeviceToken = { token: string };
type NotificationPreferences = {
  enabled: boolean | null;
  types: JsonObject | null;
  channels: JsonObject | null;
  promotion_opted_in_at: string | null;
};
type SendResult = "sent" | "invalid" | "permanent_failure" | "retry";
type RegisteredRecipient = { userId: string; role: string };

const roles = new Set([
  "client",
  "merchant",
  "captain",
  "delivery_company_admin",
  "admin",
]);
const deliveryStatuses = new Set([
  "picked_up",
  "in_transit",
  "on_the_way",
  "out_for_delivery",
  "delivered",
  "completed",
  "cancelled",
  "rejected",
]);
const optionalStatusUpdates = new Set(["pending", "confirmed", "ready"]);
const payloadKeys = [
  "event",
  "type",
  "status",
  "order_status",
  "order_id",
  "order_number",
  "order_group_id",
  "delivery_company_id",
  "company_id",
  "product_id",
  "topup_id",
  "topup_type",
  "wallet_type",
  "settlement_id",
  "sale_id",
  "invoice_number",
  "merchant_id",
  "coupon_id",
  "coupon_code",
  "banner_id",
  "promotion_kind",
  "target_type",
  "target_id",
  "stock_quantity",
  "request_id",
  "report_id",
] as const;

const uuidPattern = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;
const encoder = new TextEncoder();
const batchSize = 8;
let firebaseAccessToken: { token: string; expiresAt: number } | null = null;
let firebaseTokenRequest: Promise<string> | null = null;

function json(status: number, data: JsonObject): Response {
  return Response.json(data, { status });
}

function hasServiceAuthorization(request: Request, key: string): boolean {
  const received = request.headers.get("authorization") ?? "";
  const expected = "Bearer " + key;
  if (received.length !== expected.length) return false;
  let difference = 0;
  for (let index = 0; index < expected.length; index++) {
    difference |= received.charCodeAt(index) ^ expected.charCodeAt(index);
  }
  return difference === 0;
}

function notificationIdFromPayload(payload: unknown): string | null {
  if (payload === null || typeof payload !== "object") return null;
  const body = payload as JsonObject;
  let id = body.notification_id;
  if (
    body.type === "INSERT" && body.schema === "public" &&
    body.table === "notifications" && body.record && typeof body.record === "object"
  ) {
    id = (body.record as JsonObject).id;
  }
  return typeof id === "string" && uuidPattern.test(id) ? id : null;
}

function databaseClient(url: string, key: string) {
  return async function database<T>(
    path: string,
    method = "GET",
    body?: JsonObject,
  ): Promise<T> {
    const response = await fetch(url.replace(/\/$/, "") + "/rest/v1/" + path, {
      method,
      headers: {
        apikey: key,
        Authorization: "Bearer " + key,
        "Content-Type": "application/json",
      },
      body: body === undefined ? undefined : JSON.stringify(body),
      signal: AbortSignal.timeout(12_000),
    });
    if (!response.ok) {
      // Keep service credentials, device tokens, and notification content out of logs.
      throw new Error("Database request failed with status " + response.status);
    }
    const data = await response.text();
    return (data ? JSON.parse(data) : null) as T;
  };
}

type Database = ReturnType<typeof databaseClient>;

function tableQuery(table: string, fields: Record<string, string>): string {
  return table + "?" + new URLSearchParams(fields).toString();
}

function base64Url(bytes: Uint8Array): string {
  return btoa(String.fromCharCode(...bytes))
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");
}

function serviceAccountFromEnvironment(): ServiceAccount {
  const raw = Deno.env.get("FIREBASE_SERVICE_ACCOUNT");
  if (!raw) throw new Error("Firebase service account is unavailable");
  const account = JSON.parse(raw) as ServiceAccount;
  if (!account.project_id || !account.private_key || !account.client_email) {
    throw new Error("Firebase service account is incomplete");
  }
  return account;
}

async function exchangeFirebaseToken(): Promise<string> {
  const account = serviceAccountFromEnvironment();
  const now = Math.floor(Date.now() / 1000);
  const claims = {
    iss: account.client_email,
    sub: account.client_email,
    aud: "https://oauth2.googleapis.com/token",
    iat: now,
    exp: now + 3600,
    scope: "https://www.googleapis.com/auth/firebase.messaging",
  };
  const header = base64Url(encoder.encode(JSON.stringify({ alg: "RS256", typ: "JWT" })));
  const payload = base64Url(encoder.encode(JSON.stringify(claims)));
  const unsigned = header + "." + payload;
  const pem = account.private_key
    .replace(/-----BEGIN PRIVATE KEY-----|-----END PRIVATE KEY-----|\s/g, "");
  const keyData = Uint8Array.from(atob(pem), (character) => character.charCodeAt(0));
  const cryptoKey = await crypto.subtle.importKey(
    "pkcs8",
    keyData,
    { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signature = await crypto.subtle.sign(
    "RSASSA-PKCS1-v1_5",
    cryptoKey,
    encoder.encode(unsigned),
  );
  const response = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    body: new URLSearchParams({
      grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
      assertion: unsigned + "." + base64Url(new Uint8Array(signature)),
    }),
    signal: AbortSignal.timeout(12_000),
  });
  if (!response.ok) {
    throw new Error("Firebase authorization failed with status " + response.status);
  }
  const token = await response.json() as { access_token?: string; expires_in?: number };
  if (!token.access_token) throw new Error("Firebase returned no access token");
  firebaseAccessToken = {
    token: token.access_token,
    expiresAt: Date.now() + (token.expires_in ?? 3600) * 1000,
  };
  return token.access_token;
}

async function getFirebaseAccessToken(): Promise<string> {
  if (firebaseAccessToken && firebaseAccessToken.expiresAt > Date.now() + 60_000) {
    return firebaseAccessToken.token;
  }
  firebaseTokenRequest ??= exchangeFirebaseToken().finally(() => {
    firebaseTokenRequest = null;
  });
  return await firebaseTokenRequest;
}

async function resolveRecipient(
  database: Database,
  job: PushJob,
): Promise<RegisteredRecipient | null> {
  let userId = job.user_id;
  let expectedRole = job.target_role;
  if (!userId) {
    if (!job.store_id || (expectedRole && expectedRole !== "merchant")) return null;
    const stores = await database<{ merchant_id: string }[]>(tableQuery("stores", {
      select: "merchant_id",
      id: "eq." + job.store_id,
      limit: "1",
    }));
    userId = stores[0]?.merchant_id ?? null;
    expectedRole = "merchant";
  }
  if (!userId) return null;
  const profiles = await database<{ role: string; is_active: boolean | null }[]>(tableQuery("profiles", {
    select: "role,is_active",
    id: "eq." + userId,
    limit: "1",
  }));
  const role = profiles[0]?.role;
  if (
    !role || !roles.has(role) || profiles[0].is_active === false ||
    (expectedRole && expectedRole !== role)
  ) return null;
  return { userId, role };
}

async function allowsPush(
  database: Database,
  job: PushJob,
  recipient: RegisteredRecipient,
): Promise<boolean> {
  const records = await database<NotificationPreferences[]>(
    tableQuery("client_notification_preferences", {
      select: "enabled,types,channels,promotion_opted_in_at",
      client_id: "eq." + recipient.userId,
      limit: "1",
    }),
  );
  const preferences = records[0];
  if (preferences?.enabled === false || preferences?.channels?.push === false) {
    return false;
  }
  if (job.type === "promotion") {
    return preferences?.types?.promotion === true &&
      Boolean(preferences.promotion_opted_in_at);
  }
  if (job.type !== "order") return preferences?.types?.system !== false;
  if (preferences?.types?.order === false) return false;

  const event = job.data?.event;
  if (event !== "order_status_changed") return true;
  const status = String(job.data?.status ?? job.data?.order_status ?? "");
  switch (preferences?.types?.order_level) {
    case "important":
      return !optionalStatusUpdates.has(status);
    case "delivery_only":
      return deliveryStatuses.has(status);
    default:
      return true;
  }
}

function fcmData(
  id: string,
  job: PushJob,
  recipient: RegisteredRecipient,
): Record<string, string> {
  const data: Record<string, string> = {
    notification_id: id,
    user_id: recipient.userId,
    target_role: recipient.role,
    notification_type: job.type,
  };
  if (job.store_id) data.store_id = job.store_id;
  for (const key of payloadKeys) {
    const value = job.data?.[key];
    if (typeof value === "string" || typeof value === "number") {
      data[key] = String(value).slice(0, 256);
    }
  }
  return data;
}

async function sendFirebaseMessage(
  projectId: string,
  accessToken: string,
  token: string,
  notificationId: string,
  job: PushJob,
  data: Record<string, string>,
): Promise<SendResult> {
  try {
    const response = await fetch(
      "https://fcm.googleapis.com/v1/projects/" + encodeURIComponent(projectId) + "/messages:send",
      {
        method: "POST",
        headers: {
          Authorization: "Bearer " + accessToken,
          "Content-Type": "application/json",
        },
        body: JSON.stringify({
          message: {
            token,
            notification: {
              title: job.title.slice(0, 120),
              body: (job.body ?? "").slice(0, 360),
            },
            data,
            android: {
              priority: "high",
              notification: {
                channel_id: "ell_tall_market",
                tag: notificationId,
                sound: "default",
                visibility: "PRIVATE",
              },
            },
            apns: {
              headers: {
                "apns-push-type": "alert",
                "apns-priority": "10",
                "apns-collapse-id": notificationId,
              },
              payload: { aps: { sound: "default" } },
            },
          },
        }),
        signal: AbortSignal.timeout(12_000),
      },
    );
    if (response.ok) return "sent";

    const result = await response.json().catch(() => null) as {
      error?: { details?: { errorCode?: string }[] };
    } | null;
    if (result?.error?.details?.some((detail) => detail.errorCode === "UNREGISTERED")) {
      return "invalid";
    }
    console.warn("Firebase message rejected with status", response.status);
    if (response.status === 401) firebaseAccessToken = null;
    if (
      response.status === 408 || response.status === 429 ||
      response.status === 401 || response.status === 403 || response.status >= 500
    ) return "retry";
    return "permanent_failure";
  } catch (_) {
    console.warn("Firebase message request did not complete");
    return "retry";
  }
}

async function tokenDigest(token: string): Promise<string> {
  const hash = new Uint8Array(await crypto.subtle.digest("SHA-256", encoder.encode(token)));
  return Array.from(hash, (byte) => byte.toString(16).padStart(2, "0")).join("");
}

async function deliverPush(
  database: Database,
  notificationId: string,
  job: PushJob,
): Promise<{ sent: number; retry: boolean }> {
  const recipient = await resolveRecipient(database, job);
  if (!recipient || !await allowsPush(database, job, recipient)) {
    return { sent: 0, retry: false };
  }
  const tokens = new Set<string>();
  const pageSize = 250;
  for (let offset = 0; ; offset += pageSize) {
    const page = await database<DeviceToken[]>(tableQuery("device_tokens", {
      select: "token",
      client_id: "eq." + recipient.userId,
      role: "eq." + recipient.role,
      order: "token.asc",
      limit: String(pageSize),
      offset: String(offset),
    }));
    for (const entry of page) if (entry.token) tokens.add(entry.token);
    if (page.length < pageSize) break;
  }
  const finished = new Set(job.finished_tokens ?? []);
  const targets = await Promise.all(
    [...tokens].map(
      async (token) => ({ token, hash: await tokenDigest(token) }),
    ),
  );
  const pending = targets.filter(({ hash }) => !finished.has(hash));
  if (pending.length === 0) return { sent: 0, retry: false };

  const account = serviceAccountFromEnvironment();
  const firebaseToken = await getFirebaseAccessToken();
  const data = fcmData(notificationId, job, recipient);
  const deadline = Date.now() + 100_000;
  let sent = 0;
  let retry = false;
  for (let start = 0; start < pending.length; start += batchSize) {
    if (Date.now() >= deadline) {
      return { sent, retry: true };
    }
    const results = await Promise.allSettled(
      pending.slice(start, start + batchSize).map(async ({ token, hash }) => {
        const result = await sendFirebaseMessage(
          account.project_id,
          firebaseToken,
          token,
          notificationId,
          job,
          data,
        );
        if (result === "retry") return result;

        await database("rpc/record_notification_push_result", "POST", {
          p_notification_id: notificationId,
          p_attempt: job.attempt,
          p_token_hash: hash,
          p_result: result,
        });
        if (result === "invalid") {
          await database(tableQuery("device_tokens", {
            token: "eq." + token,
            client_id: "eq." + recipient.userId,
          }), "DELETE").catch(() => {
            console.warn("Could not remove an unregistered FCM token");
          });
        }
        return result;
      }),
    );
    for (const result of results) {
      if (result.status === "rejected" || result.value === "retry") retry = true;
      else if (result.value === "sent") sent++;
    }
  }
  return { sent, retry };
}

Deno.serve(async (request) => {
  if (request.method !== "POST") return json(405, { error: "Method not allowed" });
  const url = Deno.env.get("SUPABASE_URL");
  const serviceKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!url || !serviceKey) return json(503, { error: "Push service unavailable" });
  if (!hasServiceAuthorization(request, serviceKey)) {
    return json(403, { error: "Forbidden" });
  }

  let id: string | null = null;
  try {
    const body = await request.text();
    if (body.length > 32_768) return json(413, { error: "Payload too large" });
    id = notificationIdFromPayload(JSON.parse(body));
  } catch (_) {
    return json(400, { error: "Invalid JSON body" });
  }
  if (!id) return json(400, { error: "Missing notification identifier" });

  const database = databaseClient(url, serviceKey);
  let job: PushJob | null = null;
  try {
    job = await database<PushJob | null>("rpc/claim_notification_push", "POST", {
      p_notification_id: id,
    });
    if (!job) return json(200, { sent: 0, accepted: false });

    const outcome = await deliverPush(database, id, job);
    await database("rpc/finish_notification_push", "POST", {
      p_notification_id: id,
      p_attempt: job.attempt,
      p_retry: outcome.retry,
    });
    return json(outcome.retry ? 503 : 200, {
      sent: outcome.sent,
      retry: outcome.retry,
    });
  } catch (_) {
    console.error("Push processing failed");
    if (job) {
      await database("rpc/finish_notification_push", "POST", {
        p_notification_id: id,
        p_attempt: job.attempt,
        p_retry: true,
      }).catch(() => {
        console.error("Could not update the push outbox");
      });
    }
    return json(503, { error: "Push processing unavailable" });
  }
});

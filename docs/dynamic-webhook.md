# The dynamic webhook

One endpoint, any gateway.

```
POST /services/apexrest/gatewayforce/webhook/v2/<gatewayKey>
```

The namespaced form resolves too, if you prefer it — both were confirmed working against this org:

```
POST /services/apexrest/GatewayForce/gatewayforce/webhook/v2/<gatewayKey>
```

`PayForceWebhookRouter` contains no gateway name, no event type, no object or field name and no
payload shape. All five live in Custom Metadata, so adding a gateway is rows plus one verifier
class — never an edit to the router.

The existing endpoints (`/gatewayforce/webhook/stripe` and `.../stripe/subscription`) are untouched
and still live. This is a second door, not a replacement.

---

## Ready-to-run test request

### 1. cURL — the sample Stripe payload

```bash
curl -i -X POST \
  "https://YOUR_MY_DOMAIN.my.salesforce.com/services/apexrest/gatewayforce/webhook/v2/stripe" \
  -H "Authorization: Bearer $ACCESS_TOKEN" \
  -H "Content-Type: application/json" \
  -d '{
    "id": "evt_3QbFakeEventId0001",
    "object": "event",
    "api_version": "2024-06-20",
    "created": 1757500000,
    "type": "payment_intent.succeeded",
    "livemode": false,
    "data": {
      "object": {
        "id": "pi_3QbFakePaymentIntent01",
        "object": "payment_intent",
        "amount": 200000,
        "amount_received": 200000,
        "currency": "usd",
        "status": "succeeded",
        "created": 1757500000,
        "payment_method_types": ["card"],
        "description": "Invoice 1042",
        "metadata": { "payment_request": "PR-02797" }
      }
    }
  }'
```

Get `$ACCESS_TOKEN` with:

```bash
sf org display --verbose --json
```

…and read `result.accessToken` and `result.instanceUrl`. `--verbose` matters: without it the token
comes back masked, and every request is answered `401 INVALID_AUTH_HEADER` regardless of the path —
which looks exactly like a URL problem and is not one.

### 2. What you will get back, and why

| Response | Meaning |
|---|---|
| `{"status":"ok","message":"Stripe_Payment_Captured: inserted ..."}` | Routed and written |
| `{"status":"not_verified","message":"Stripe does not recognise event evt_..."}` **200** | **This is what the payload above returns.** See below |
| `{"status":"duplicate"}` **200** | The event id was already processed |
| `{"status":"ignored"}` **200** | Verified, but no route is configured for that event type |
| `{"status":"unknown_gateway"}` **404** | No active `Webhook_Gateway__mdt` for that URL segment |
| `{"status":"handled_with_errors"}` **200** | A handler threw; see `Webhook_Event__c.Processing_Error__c` |

**The sample payload above will be refused, and that is the system working.** Stripe deliveries are
verified by asking Stripe what the event says, not by trusting the body — because this platform
keeps secrets in Named Credentials, which by design will not hand a value back to Apex, so the HMAC
in `Stripe-Signature` cannot be computed without weakening where the secret lives. Calling Stripe
back needs no shared secret and survives a leaked signing one.

So a made-up `evt_` id resolves to nothing and is dropped. That is the check doing its job.

### 3. Making it actually write a record

Use a **real** test-mode event id, which Stripe will confirm:

```bash
# either: make something happen, then take the newest event id
stripe trigger payment_intent.succeeded
stripe events list --limit 1

# or from the Dashboard: Developers -> Events -> copy the evt_... id
```

Put that id in `"id"` and re-post. The body's `data` is then ignored entirely — Stripe's own copy of
the event is what gets routed and recorded, which is why a forged body naming a real id is harmless.

### 4. Proving the routing without Stripe at all

The verifier is the only part that needs Stripe. To see the paths, the routes and the field mappings
resolve against the configuration actually deployed in this org:

```bash
sf apex run --file scripts/webhook-smoke-test.apex
```

It prints where every value came from — which path found it, which route claimed the event, and what
each mapping produced:

```
SMOKE gateway=Stripe idPath=id typePath=type dataPath=data.object
SMOKE parsed id=evt_smoke_1789107846603 type=payment_intent.succeeded
SMOKE subject amount_received=2000.00
SMOKE routes configured for stripe: 1
SMOKE   Stripe_Payment_Captured <- payment_intent.succeeded -> Payment__c (handler: RecordWriter)
SMOKE   amount_received        -> Amount__c                     [Cents]       = 200000
SMOKE   id                     -> Gateway_Transaction_Token__c  [Text]        = pi_smoke_...
SMOKE   payment_method_types.0 -> Payment_Method_Type__c        [Text]        = card
SMOKE   created                -> Processed_Date__c             [UnixSeconds] = 1789107846
SMOKE   (default)              -> Status__c                     [Text]        = Captured
```

It deliberately does not call `PayForceWebhookRouter.handle()`. Doing so would mean either asking
Stripe about an id that does not exist, or swapping the verifier out — and outside a test the only
way to swap a verifier is to change deployed configuration, which is not something a smoke test
should do to a live org.

### 5. Postman

Import `docs/postman/gatewayforce-webhook.postman_collection.json`. Set two collection variables:

| Variable | Value |
|---|---|
| `instanceUrl` | `https://YOUR_MY_DOMAIN.my.salesforce.com` |
| `accessToken` | from `sf org display --json` |

---

## Adding a gateway

Three rows and one class. Nothing in the router changes.

### 1. `Webhook_Gateway__mdt` — where things live in *their* payload

| Field | Stripe | A gateway that nests differently |
|---|---|---|
| `Gateway_Key__c` | `stripe` | `razorpay` |
| `Verifier_Class__c` | `PayForceStripeWebhookVerifier` | `PayForceRazorpayWebhookVerifier` |
| `Event_Id_Path__c` | `id` | `payload.payment.entity.id` |
| `Event_Type_Path__c` | `type` | `event` |
| `Data_Path__c` | `data.object` | `payload.payment.entity` |
| `Is_Active__c` | ✅ | ✅ |

Paths are dotted, and a numeric segment indexes an array: `charges.data.0.id`.

### 2. `Webhook_Route__mdt` — what answers to which event

| Field | Example |
|---|---|
| `Gateway_Key__c` | `razorpay` |
| `Event_Type__c` | `payment.captured`, or `payment.*` to catch every one |
| `Handler_Class__c` | *blank* — uses `PayForceWebhookRecordWriter` |
| `Target_Object__c` | `Payment__c`, or any object at all |
| `Match_Field__c` | the field that says "this is the same thing again" |
| `Sequence__c` | order, when several routes match one delivery |

Several routes may match one event. All of them run.

### 3. `Webhook_Field_Mapping__mdt` — which value lands where

| `Source_Path__c` | `Target_Field__c` | `Value_Type__c` |
|---|---|---|
| `id` | `Gateway_Transaction_Token__c` | `Text` |
| `amount` | `Amount__c` | `Cents` — minor units, ÷100 |
| `created_at` | `Processed_Date__c` | `UnixSeconds` |
| *(blank)* | `Status__c` | `Text`, `Default_Value__c` = `Captured` |

Types: `Text`, `Decimal`, `Cents`, `Integer`, `Boolean`, `Date`, `DateTime`, `UnixSeconds`, `Json`.

#### `Value_Map__c` — when their vocabulary is not yours

Every gateway names things its own way and none of them consulted your picklists. Stripe says `card`,
Razorpay says `upi`, `Payment_Method_Type__c` is restricted and wants `Credit Card` — and a
restricted picklist rejects the **whole record** over it, not just the field:

```
INVALID_OR_NULL_FOR_RESTRICTED_PICKLIST, Payment Method Type: bad value for restricted picklist
field: card
```

So the mapping can carry a translation:

```
card=Credit Card;us_bank_account=ACH;sepa_debit=Bank Transfer;*=Credit Card
```

Applied before the type conversion, because the map speaks the gateway's vocabulary — which is what
arrived. Keys are matched case-insensitively.

**The `*` key is a fallback for anything unlisted**, and it is what makes a restricted picklist safe:
a payment method the gateway adds next year lands on something the field accepts instead of failing
the delivery. With no `*`, an unlisted value passes through untouched — right for a free-text field,
where translating some values and dropping the rest would lose real data.

The alternative — clearing `Source_Path__c` so a fixed `Default_Value__c` applies — does stop the
error, but every payment then reads `Credit Card` whether it was a card or a bank transfer. That is
not a translation.

Paths are relative to the gateway's `Data_Path__c`, so a mapping says `amount`, not
`data.object.amount` — and keeps meaning the same thing on a gateway that nests deeper.

> **A required field on the target object must have a mapping.** The writer offers no way around
> one, and should not: the record would be rejected either way, and failing loudly says which
> mapping is missing.

### 4. The verifier

Twenty lines. `PayForceStripeWebhookVerifier` is the worked example:

```apex
public class PayForceRazorpayWebhookVerifier implements PayForceWebhookVerifier {
    public PayForceWebhookVerification verify(
        Webhook_Gateway__mdt gateway, RestRequest request, String body
    ) {
        // Whatever this gateway's proof is. Return:
        //   trust(body)        - genuine, route this
        //   reject(reason)     - forged; the sender is told 401
        //   dropQuietly(reason) - not genuine but retrying will not help; answered 200
        return PayForceWebhookVerification.trust(body);
    }
}
```

A verifier that cannot be resolved **refuses**. "We could not tell whether this was genuine" and "it
is genuine" are different answers, and a typo in a configuration row must not turn this into an open
endpoint.

---

## Custom work

When a route needs more than field mapping, name a class in `Handler_Class__c`:

```apex
public class CloseTheInvoice implements PayForceWebhookHandler {
    public String handle(PayForceWebhookEvent event, Webhook_Route__mdt route) {
        String reference = PayForceWebhookEvent.asText(event.dataValue('metadata.payment_request'));
        Decimal paid = PayForceWebhookEvent.asMajorUnits(event.dataValue('amount_received'));
        // ... your work ...
        return 'closed ' + reference;     // a line for the delivery record
    }
}
```

Throwing is how a handler fails. The router records the message against the delivery and either
stops or carries on, per the route's `Stop_On_Error__c`.

---

## Idempotence and failure

Every verified delivery is recorded as a `Webhook_Event__c` keyed on the gateway's own event id. A
repeat is answered `200 duplicate` without running anything twice — gateways retry until they get a
2xx and will deliver the same event again regardless.

**A delivery that FAILED is not a duplicate.** It is let through again and its row reused. "We have
seen this id" and "this event has been dealt with" are different statements, and only the second is
a reason to stop — otherwise a handler failing once (a picklist rejecting a value, say) would block
every retry of that event forever, and the only way out would be deleting the row by hand.

Once a delivery is real, the answer is `200` even when a handler fails. A non-2xx tells the gateway
to try again, and the retry would run the same handler against the same payload and fail the same
way. The failure is written to `Processing_Error__c` for a human instead. Only an unverifiable,
unparseable or unknown request gets a 4xx.

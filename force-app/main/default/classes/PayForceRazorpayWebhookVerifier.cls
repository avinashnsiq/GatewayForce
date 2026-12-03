/**
 * PayForceRazorpayWebhookVerifier
 * -------------------------------
 * Proves a Razorpay delivery is real. Named by Webhook_Gateway__mdt.Verifier_Class__c and reached by the router
 * through Type.forName - never imported.
 *
 * HOW RAZORPAY SIGNS A DELIVERY
 *   Razorpay does not answer a callback the way Stripe and PayPal's verifiers rely on. It signs the RAW body:
 *   the X-Razorpay-Signature header is the lower-case hex HMAC-SHA256 of the exact bytes posted, keyed on the
 *   webhook secret the admin typed when registering the webhook in the Razorpay Dashboard. That secret is kept
 *   on Razorpay_Webhook_Secret__c (the encrypted credential store would not hand it back to Apex), so the check
 *   is a real HMAC, the same position PayForceBraintreeWebhookVerifier takes.
 *
 * WHICH MERCHANT
 *   A delivery names no merchant, so the connection that owns it is the Razorpay connection whose webhook secret
 *   reproduces the signature. Any such connection counts, active or not: Razorpay keeps delivering for a few
 *   days after an admin switches gateway, and refusing those would lose payments that really happened. A
 *   delivery signed with a secret this org does not hold is refused with a 401 - nothing here trusts a body
 *   because it claims to be from Razorpay.
 *
 * WHAT IT RETURNS
 *   A rebuilt body, not the posted one:
 *     { notificationId, eventType, merchantId, connectionId, payment: { id, orderId, status, amount, ... } }
 *   Only payment.* events are acted on. Everything else Razorpay can send (orders, refunds, settlements, disputes,
 *   subscriptions) is real but not ours to act on yet, and is acknowledged and dropped.
 *
 * UNVERIFIED AGAINST A LIVE DELIVERY
 *   The field names read below follow Razorpay's published webhook payload (payload.payment.entity) and the
 *   X-Razorpay-Event-Id header, not a delivery this app has received. The signature arithmetic is the documented one.
 */
public without sharing class PayForceRazorpayWebhookVerifier implements PayForceWebhookVerifier {

    /** Bounds how many connections one delivery can cost a look at. */
    @TestVisible
    private static final Integer MAX_CONNECTIONS = 5;

    public PayForceWebhookVerification verify(Webhook_Gateway__mdt gateway, RestRequest request, String body) {
        String signature = headerOf(request, 'X-Razorpay-Signature');
        if (String.isBlank(signature) || String.isBlank(body)) {
            return PayForceWebhookVerification.reject('The delivery carries no X-Razorpay-Signature or no body.');
        }

        Gateway_Connection__c owner = connectionFor(signature, body);
        if (owner == null) {
            return PayForceWebhookVerification.reject(
                'The signature does not match any Razorpay connection with a saved Webhook Secret, so this delivery cannot be verified.'
            );
        }

        Map<String, Object> parsed;
        try {
            parsed = (Map<String, Object>) JSON.deserializeUntyped(body);
        } catch (Exception e) {
            return PayForceWebhookVerification.reject('The verified body is not a JSON object.');
        }
        String eventType = text(parsed.get('event'));
        Map<String, Object> payload = asMap(parsed.get('payload'));
        Map<String, Object> paymentNode = payload == null ? null : asMap(payload.get('payment'));
        Map<String, Object> entity = paymentNode == null ? null : asMap(paymentNode.get('entity'));
        if (String.isBlank(eventType) || !eventType.startsWith('payment.') || entity == null) {
            return PayForceWebhookVerification.dropQuietly(
                'Not a Razorpay payment event (' + eventType + '). Nothing was acted on.'
            );
        }
        String paymentId = text(entity.get('id'));
        if (String.isBlank(paymentId)) {
            return PayForceWebhookVerification.reject('The verified payment event names no payment.');
        }

        // Razorpay retries a delivery with the same event id, which is what makes a retry recognisable.
        String eventId = headerOf(request, 'X-Razorpay-Event-Id');
        if (String.isBlank(eventId)) {
            eventId = 'razorpay:' + eventType + ':' + paymentId + ':' + text(parsed.get('created_at'));
        }

        Map<String, Object> card = asMap(entity.get('card'));
        return PayForceWebhookVerification.trust(JSON.serialize(new Map<String, Object>{
            'notificationId' => eventId,
            'eventType' => eventType,
            'merchantId' => String.valueOf(owner.Merchant__c),
            'connectionId' => String.valueOf(owner.Id),
            'payment' => new Map<String, Object>{
                'id' => paymentId,
                'orderId' => text(entity.get('order_id')),
                'status' => text(entity.get('status')),
                'amount' => text(entity.get('amount')),
                'currency' => text(entity.get('currency')),
                'method' => text(entity.get('method')),
                'cardType' => card == null ? null : text(card.get('type')),
                'errorDescription' => text(entity.get('error_description'))
            }
        }));
    }

    // ------------------------------------------------------------------ signature

    /** The connection whose Webhook Secret reproduces the signature, or null. */
    @TestVisible
    private static Gateway_Connection__c connectionFor(String signature, String body) {
        String claimed = signature.trim().toLowerCase();
        for (Gateway_Connection__c connection : razorpayConnections()) {
            if (constantTimeEquals(claimed, hmacHex(connection.Razorpay_Webhook_Secret__c.trim(), body))) {
                return connection;
            }
        }
        return null;
    }

    /** Razorpay's scheme: lower-case hex HMAC-SHA256 over the raw body, keyed on the webhook secret. */
    @TestVisible
    private static String hmacHex(String webhookSecret, String body) {
        return EncodingUtil.convertToHex(
            Crypto.generateMac('HmacSHA256', Blob.valueOf(body), Blob.valueOf(webhookSecret))
        ).toLowerCase();
    }

    private static Boolean constantTimeEquals(String a, String b) {
        if (a == null || b == null || a.length() != b.length()) {
            return false;
        }
        Integer difference = 0;
        for (Integer i = 0; i < a.length(); i++) {
            difference = difference | (a.charAt(i) ^ b.charAt(i));
        }
        return difference == 0;
    }

    @TestVisible
    private static List<Gateway_Connection__c> razorpayConnections() {
        return [
            SELECT Id, Name, Merchant__c, Gateway_Name__c, Razorpay_Webhook_Secret__c
            FROM Gateway_Connection__c
            WHERE Gateway_Name__c = :PayForceRazorpayAdapter.GATEWAY_NAME
              AND Razorpay_Webhook_Secret__c != NULL
            ORDER BY Is_Active__c DESC, Is_Default__c DESC, LastModifiedDate DESC
            LIMIT :MAX_CONNECTIONS
        ];
    }

    // ------------------------------------------------------------------ helpers

    /** A request header by name, whatever case the platform gave its key. */
    private static String headerOf(RestRequest request, String name) {
        if (request == null || request.headers == null) {
            return null;
        }
        for (String key : request.headers.keySet()) {
            if (key != null && key.equalsIgnoreCase(name)) {
                return request.headers.get(key);
            }
        }
        return null;
    }

    private static Map<String, Object> asMap(Object value) {
        return (value instanceof Map<String, Object>) ? (Map<String, Object>) value : null;
    }

    private static String text(Object value) {
        return (value == null) ? null : String.valueOf(value);
    }
}

/**
 * PayForcePayPalWebhookVerifier
 * -----------------------------
 * Proves a PayPal delivery is real by asking PayPal, the same shape PayForceStripeWebhookVerifier
 * and PayForceAuthorizeNetWebhookVerifier already use for their own gateways. Named by
 * Webhook_Gateway__mdt.Verifier_Class__c and reached by the router through Type.forName - never
 * imported.
 *
 * WHY A CALLBACK AND NOT A LOCALLY COMPUTED SIGNATURE
 *   PayPal signs each delivery (PAYPAL-TRANSMISSION-SIG, over PAYPAL-TRANSMISSION-ID, PAYPAL-
 *   TRANSMISSION-TIME, the Webhook ID and a CRC32 of the body) with a certificate PayPal itself
 *   publishes at PAYPAL-CERT-URL - checking it locally would mean Apex fetching and validating that
 *   certificate chain itself. PayPal's own /v1/notifications/verify-webhook-signature endpoint does
 *   exactly that and is what every one of PayPal's own server SDKs calls instead of doing it by
 *   hand, so this class hands PayPal the same five transmission headers, the raw body, and the
 *   Webhook ID PayPal itself needs to be told (see PayPal_Webhook_Id__c) and trusts the verdict.
 *
 * WHAT IT RETURNS
 *   A rebuilt body, not the posted one:
 *     { notificationId, eventType, merchantId, resource: { id, status, amount, currencyCode } }
 *   notificationId and eventType are the posted values - they only choose a dedupe key and a route.
 *   resource is read straight off the posted event's own "resource" object: unlike Authorize.Net,
 *   PayPal's verify call proves the WHOLE posted body is genuine (the signature covers it), so there
 *   is no separate "ask the gateway again" step the way an unsigned callback needs - a verified
 *   body's own resource is the authoritative one.
 *
 * WHICH MERCHANT
 *   The URL carries the gateway, not the merchant. Every active PayPal connection with saved
 *   credentials AND a saved Webhook ID is tried in turn (at most MAX_CONNECTIONS) until one verifies:
 *   a Webhook ID only verifies deliveries sent to the app it was registered against, so the
 *   connection that verifies is the owner.
 *
 * 2xx OR NOT
 *   An event this app has no route for is dropped quietly (2xx) by the router itself once verified,
 *   the same as any other gateway - not this class's concern. A body that never verifies against any
 *   connection, or one this class could not even ask PayPal about, is refused (4xx) so PayPal
 *   retries once whatever is wrong here is fixed.
 *
 * UNVERIFIED
 *   Never exercised against a real PayPal delivery. The header names and verify-webhook-signature
 *   contract follow PayPal's published documentation; see PayForcePayPalAdapter's own header for
 *   the same caveat.
 */
public without sharing class PayForcePayPalWebhookVerifier implements PayForceWebhookVerifier {

    /** Bounds the callouts one delivery can cause, however many PayPal connections the org has. */
    @TestVisible
    private static final Integer MAX_CONNECTIONS = 5;

    private static final String HEADER_TRANSMISSION_ID = 'PAYPAL-TRANSMISSION-ID';
    private static final String HEADER_TRANSMISSION_TIME = 'PAYPAL-TRANSMISSION-TIME';
    private static final String HEADER_CERT_URL = 'PAYPAL-CERT-URL';
    private static final String HEADER_AUTH_ALGO = 'PAYPAL-AUTH-ALGO';
    private static final String HEADER_TRANSMISSION_SIG = 'PAYPAL-TRANSMISSION-SIG';

    public PayForceWebhookVerification verify(
        Webhook_Gateway__mdt gateway, RestRequest request, String body
    ) {
        Object parsedEvent = parse(body);
        Map<String, Object> posted = asMap(parsedEvent);
        if (posted == null) {
            return PayForceWebhookVerification.reject('The body is not a JSON object.');
        }

        String eventType = text(posted.get('event_type'));
        if (String.isBlank(eventType)) {
            return PayForceWebhookVerification.reject('The body carries no event_type to route on.');
        }

        String transmissionId = headerValue(request, HEADER_TRANSMISSION_ID);
        String transmissionTime = headerValue(request, HEADER_TRANSMISSION_TIME);
        String certUrl = headerValue(request, HEADER_CERT_URL);
        String authAlgo = headerValue(request, HEADER_AUTH_ALGO);
        String transmissionSig = headerValue(request, HEADER_TRANSMISSION_SIG);
        if (String.isBlank(transmissionId) || String.isBlank(transmissionTime) || String.isBlank(certUrl)
            || String.isBlank(authAlgo) || String.isBlank(transmissionSig)) {
            return PayForceWebhookVerification.reject(
                'This delivery is missing one of PayPal\'s transmission headers, so it cannot be verified.'
            );
        }

        List<Gateway_Connection__c> connections = payPalConnections();
        if (connections.isEmpty()) {
            return PayForceWebhookVerification.reject(
                'No active PayPal gateway connection with saved credentials and a saved Webhook ID, ' +
                'so this delivery cannot be verified.'
            );
        }

        String couldNotAsk = null;
        for (Gateway_Connection__c connection : connections) {
            PayForcePayPalAdapter.VerificationResult result;
            try {
                result = PayForcePayPalAdapter.verifyWebhookSignature(
                    connection, transmissionId, transmissionTime, certUrl, authAlgo, transmissionSig, parsedEvent
                );
            } catch (Exception e) {
                couldNotAsk = e.getMessage();
                continue;
            }
            if (result.verified == true) {
                return PayForceWebhookVerification.trust(trustedBody(posted, eventType, connection));
            }
            couldNotAsk = result.errorMessage;
        }

        // Every connection was asked and none verified it: a forged or stale delivery, not ours to
        // fix by retrying. couldNotAsk still gets logged on the rejection either way, so a genuine
        // "PayPal was unreachable" is not silently indistinguishable from "this was forged" in the
        // delivery record a human would read afterwards.
        return PayForceWebhookVerification.reject(
            'PayPal did not verify this delivery against any connected account' +
            (String.isBlank(couldNotAsk) ? '.' : (': ' + couldNotAsk))
        );
    }

    /**
     * Rebuilds the body in the shape Webhook_Gateway__mdt's paths for PayPal read: notificationId,
     * eventType, merchantId and a resource object carrying the one capture/refund/dispute this
     * event is about.
     */
    private static String trustedBody(Map<String, Object> posted, String eventType, Gateway_Connection__c connection) {
        Map<String, Object> resource = asMap(posted.get('resource'));
        Map<String, Object> amount = (resource == null) ? null : asMap(resource.get('amount'));
        String notificationId = text(posted.get('id'));
        if (String.isBlank(notificationId)) {
            notificationId = 'paypal:' + (resource == null ? 'unknown' : text(resource.get('id'))) + ':' + eventType;
        }
        return JSON.serialize(new Map<String, Object>{
            'notificationId' => notificationId,
            'eventType' => eventType,
            'merchantId' => String.valueOf(connection.Merchant__c),
            'resource' => new Map<String, Object>{
                'id' => (resource == null) ? null : text(resource.get('id')),
                'status' => (resource == null) ? null : text(resource.get('status')),
                'amount' => (amount == null) ? null : text(amount.get('value')),
                'currencyCode' => (amount == null) ? null : text(amount.get('currency_code')),
                /*
                 * A dispute's own resource has no "id" naming the capture it is about - PayPal's
                 * dispute payload names it under disputed_transactions instead. Read defensively:
                 * this is the one field PayForcePayPalAdapter's own header already flags as
                 * unverified against a live payload.
                 */
                'disputedTransactionId' => firstDisputedTransactionId(resource)
            }
        });
    }

    private static String firstDisputedTransactionId(Map<String, Object> resource) {
        if (resource == null) {
            return null;
        }
        Object rawList = resource.get('disputed_transactions');
        if (!(rawList instanceof List<Object>) || ((List<Object>) rawList).isEmpty()) {
            return null;
        }
        Map<String, Object> first = asMap(((List<Object>) rawList)[0]);
        return (first == null) ? null : text(first.get('seller_transaction_id'));
    }

    /**
     * The connections this could be about: active, on PayPal, with a Client ID/Secret AND a
     * Webhook ID saved - a connection with no Webhook ID can never verify anything, so asking it
     * would only spend a callout to learn what this query already knows.
     */
    @TestVisible
    private static List<Gateway_Connection__c> payPalConnections() {
        return [
            SELECT Id, Name, Merchant__c, Gateway_Name__c, Named_Credential_API_Name__c,
                   PayPal_Client_Id__c, PayPal_Client_Secret__c, PayPal_Webhook_Id__c
            FROM Gateway_Connection__c
            WHERE Gateway_Name__c = :PayForceGatewayService.PAYPAL_GATEWAY_NAME
              AND Is_Active__c = TRUE
              AND Named_Credential_API_Name__c != NULL
              AND PayPal_Client_Id__c != NULL
              AND PayPal_Client_Secret__c != NULL
              AND PayPal_Webhook_Id__c != NULL
            ORDER BY Is_Default__c DESC, LastModifiedDate DESC
            LIMIT :MAX_CONNECTIONS
        ];
    }

    /** RestRequest.headers is keyed however the caller sent it; PayPal's own casing is matched case-insensitively. */
    private static String headerValue(RestRequest request, String name) {
        if (request == null || request.headers == null) {
            return null;
        }
        for (String key : request.headers.keySet()) {
            if (key.equalsIgnoreCase(name)) {
                return request.headers.get(key);
            }
        }
        return null;
    }

    private static Object parse(String body) {
        if (String.isBlank(body)) {
            return null;
        }
        try {
            return JSON.deserializeUntyped(body);
        } catch (Exception e) {
            return null;
        }
    }

    private static Map<String, Object> asMap(Object value) {
        return (value instanceof Map<String, Object>) ? (Map<String, Object>) value : null;
    }

    private static String text(Object value) {
        return (value == null) ? null : String.valueOf(value);
    }
}

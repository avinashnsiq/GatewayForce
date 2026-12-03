/**
 * PayForceAuthorizeNetWebhookVerifier
 * -----------------------------------
 * Proves an Authorize.Net delivery is real by asking Authorize.Net, the same way
 * PayForceStripeWebhookVerifier does for Stripe. Named by Webhook_Gateway__mdt.Verifier_Class__c and
 * reached by the router through Type.forName - never imported.
 *
 * WHY A CALLBACK AND NOT THE X-ANET-SIGNATURE HEADER
 *   Authorize.Net signs each delivery with HMAC-SHA512 over the raw body, keyed by the merchant's
 *   Signature Key. This platform keeps secrets in the encrypted credential store, which by design
 *   will not hand a value back to Apex (see PayForceCredentialService), so there is no way to compute
 *   that HMAC without first moving the key somewhere weaker. The Signature Key is collected in the
 *   Config Hub, but nothing can read it back - it cannot be the basis of a check.
 *
 *   Asking Authorize.Net what a transaction is needs no shared secret, and is the stronger position:
 *   the posted body is treated as a rumour and used for one thing, the transaction id. What gets
 *   routed is Authorize.Net's own answer to getTransactionDetails, so a forged body naming a real id
 *   changes nothing (the id's true status is reported regardless of what the forgery claimed), and
 *   one naming an id Authorize.Net never issued is dropped.
 *
 * WHAT IT RETURNS
 *   A rebuilt body, not the posted one:
 *     { notificationId, eventType, merchantId, transaction: { transId, transactionStatus, ... } }
 *   notificationId and eventType are the posted values - they only choose a dedupe key and a route, and
 *   neither can make a handler do anything the verified transaction status does not support. Everything
 *   a handler acts on is inside `transaction`, and merchantId is the connection that could see the
 *   transaction, so a delivery can never be attributed to a merchant that does not own it.
 *
 * WHICH MERCHANT
 *   The URL carries the gateway, not the merchant. Every active Authorize.Net connection with saved
 *   credentials is asked in turn (at most MAX_CONNECTIONS) until one finds the transaction: an
 *   Authorize.Net login only sees its own account's transactions, so the one that answers is the owner.
 *
 * 2xx OR NOT
 *   Not an Authorize.Net payment event, or a transaction Authorize.Net does not know, is dropped
 *   quietly (2xx): retrying will never change the answer. A failure to ask - no credentials, a timeout,
 *   a rejected login - is refused (4xx) so that Authorize.Net delivers it again once that is fixed.
 */
public without sharing class PayForceAuthorizeNetWebhookVerifier implements PayForceWebhookVerifier {

    /** Every payment event Authorize.Net sends is named net.authorize.payment.<something>. */
    @TestVisible
    private static final String PAYMENT_EVENT_PREFIX = 'net.authorize.payment.';

    /** The kind of thing a payment event is about; the only one this can verify. */
    private static final String TRANSACTION_ENTITY = 'transaction';

    /** A transaction id is digits only. Anything else is refused before it is sent anywhere. */
    private static final Pattern TRANSACTION_ID = Pattern.compile('^[0-9]{1,20}$');

    /** Bounds the callouts one delivery can cause, however many connections the org has. */
    @TestVisible
    private static final Integer MAX_CONNECTIONS = 5;

    public PayForceWebhookVerification verify(
        Webhook_Gateway__mdt gateway, RestRequest request, String body
    ) {
        Map<String, Object> posted = asMap(parse(body));
        if (posted == null) {
            return PayForceWebhookVerification.reject('The body is not a JSON object.');
        }

        String eventType = text(posted.get('eventType'));
        if (String.isBlank(eventType) || !eventType.startsWith(PAYMENT_EVENT_PREFIX)) {
            // A customer-profile or subscription event, say: real, but not a payment, and not ours to act on.
            return PayForceWebhookVerification.dropQuietly(
                'Not an Authorize.Net payment event (' + eventType + '). Nothing was acted on.'
            );
        }

        Map<String, Object> payload = asMap(posted.get('payload'));
        String entity = (payload == null) ? null : text(payload.get('entityName'));
        if (payload == null || !TRANSACTION_ENTITY.equals(entity)) {
            return PayForceWebhookVerification.dropQuietly(
                'The event is about "' + entity + '", not a transaction. Nothing was acted on.'
            );
        }

        String transactionId = text(payload.get('id'));
        if (String.isBlank(transactionId) || !TRANSACTION_ID.matcher(transactionId).matches()) {
            return PayForceWebhookVerification.reject('The body carries no valid transaction id to verify.');
        }

        List<Gateway_Connection__c> connections = authorizeNetConnections();
        if (connections.isEmpty()) {
            // Refused rather than trusted: an org with no Authorize.Net connection has no business acting
            // on a body claiming to be from Authorize.Net.
            return PayForceWebhookVerification.reject(
                'No active Authorize.Net gateway connection with saved credentials, so this delivery cannot be verified.'
            );
        }

        String couldNotAsk = null;
        for (Gateway_Connection__c connection : connections) {
            PayForceGatewayService.TransactionDetails details;
            try {
                details = PayForceGatewayService.authorizeNetTransactionDetails(connection, transactionId);
            } catch (PayForceGatewayService.GatewayException e) {
                couldNotAsk = e.getMessage();
                continue;
            }
            if (details.found == true) {
                return PayForceWebhookVerification.trust(trustedBody(posted, eventType, connection, details));
            }
            if (details.unavailable == true) {
                couldNotAsk = details.errorMessage;
            }
        }

        if (couldNotAsk != null) {
            // Ours to fix, not the sender's fault: refuse so Authorize.Net tries again.
            return PayForceWebhookVerification.reject('Authorize.Net could not be asked: ' + couldNotAsk);
        }
        return PayForceWebhookVerification.dropQuietly(
            'Authorize.Net does not recognise transaction ' + transactionId + '. Nothing was acted on.'
        );
    }

    /**
     * Authorize.Net's own account of the transaction, in the shape the Webhook_Gateway__mdt paths read.
     *
     * notificationId falls back to something derived from the transaction so a delivery with none still
     * has a dedupe key - one per transaction and status, which is exactly "have I acted on this".
     */
    private static String trustedBody(
        Map<String, Object> posted, String eventType, Gateway_Connection__c connection,
        PayForceGatewayService.TransactionDetails details
    ) {
        String notificationId = text(posted.get('notificationId'));
        if (String.isBlank(notificationId)) {
            notificationId = 'anet:' + details.transactionId + ':' + details.transactionStatus;
        }
        return JSON.serialize(new Map<String, Object>{
            'notificationId' => notificationId,
            'eventType' => eventType,
            'merchantId' => String.valueOf(connection.Merchant__c),
            'transaction' => new Map<String, Object>{
                'transId' => details.transactionId,
                'transactionStatus' => details.transactionStatus,
                'transactionType' => details.transactionType,
                'amount' => details.amount,
                'isBankAccount' => details.isBankAccount
            }
        });
    }

    /**
     * The connections this could be about: active, on Authorize.Net, with credentials saved.
     * Default first, then most recently changed, capped so one forged delivery cannot cost many calls.
     */
    @TestVisible
    private static List<Gateway_Connection__c> authorizeNetConnections() {
        return [
            SELECT Id, Name, Merchant__c, Gateway_Name__c, Named_Credential_API_Name__c,
                   Authorize_Net_Api_Login_Id__c, Authorize_Net_Transaction_Key__c
            FROM Gateway_Connection__c
            WHERE Gateway_Name__c = :PayForceGatewayService.AUTHORIZE_NET_GATEWAY_NAME
              AND Is_Active__c = TRUE
              AND Named_Credential_API_Name__c != NULL
              AND Authorize_Net_Api_Login_Id__c != NULL
              AND Authorize_Net_Transaction_Key__c != NULL
            ORDER BY Is_Default__c DESC, LastModifiedDate DESC
            LIMIT :MAX_CONNECTIONS
        ];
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

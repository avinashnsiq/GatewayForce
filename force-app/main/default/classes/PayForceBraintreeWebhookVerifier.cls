/**
 * PayForceBraintreeWebhookVerifier
 * --------------------------------
 * Proves a Braintree delivery is real. Named by Webhook_Gateway__mdt.Verifier_Class__c and reached by the
 * router through Type.forName - never imported.
 *
 * HOW BRAINTREE SIGNS A DELIVERY
 *   The body is form-encoded: bt_payload (base64 of an XML notification) and bt_signature
 *   ("<public key>|<hex HMAC-SHA1 of bt_payload>", more than one pair joined by "&" while a key is being
 *   rotated). The HMAC is keyed on the SHA-1 DIGEST of the merchant's Private Key, not on the key itself.
 *   Unlike Authorize.Net's signature key, the Private Key is readable by Apex here (it is kept on
 *   Braintree_Private_Key__c for the same reason the API calls need it), so the check is a real HMAC
 *   rather than a callback.
 *
 * WHICH MERCHANT
 *   The signature names the public key it was made with, so the connection that owns the delivery is the
 *   active Braintree connection holding that public key. A delivery signed with a key this org does not
 *   hold is refused (4xx) - nothing here trusts a body just because it claims to be from Braintree.
 *
 * WHAT IT RETURNS
 *   A rebuilt body, not the posted one:
 *     { notificationId, eventType, merchantId, transaction: { transId, graphQlId, status, amount, ... } }
 *   Only transaction notifications are acted on. Anything else Braintree sends (subscription, dispute,
 *   merchant account, and the "check" it sends when a URL is first saved) is real but not ours to act on,
 *   and is acknowledged and dropped.
 *
 * THE URL-SAVE CHALLENGE
 *   When a webhook URL is saved in the Braintree Control Panel it is first sent a GET with a bt_challenge.
 *   The answer is "<public key>|<hex HMAC-SHA1 of the challenge>"; see challengeResponse and the router's
 *   @HttpGet.
 */
public without sharing class PayForceBraintreeWebhookVerifier implements PayForceWebhookVerifier {

    /** Bounds how many connections one delivery can cost a look at. */
    @TestVisible
    private static final Integer MAX_CONNECTIONS = 5;

    public PayForceWebhookVerification verify(Webhook_Gateway__mdt gateway, RestRequest request, String body) {
        Map<String, String> form = parseForm(body);
        String signature = form.get('bt_signature');
        String payload = form.get('bt_payload');
        if (String.isBlank(signature) || String.isBlank(payload)) {
            return PayForceWebhookVerification.reject('The body carries no bt_signature / bt_payload.');
        }

        Gateway_Connection__c owner = connectionFor(signature, payload);
        if (owner == null) {
            return PayForceWebhookVerification.reject(
                'The signature does not match any active Braintree connection with saved keys, so this delivery cannot be verified.'
            );
        }

        Dom.XmlNode root;
        try {
            Dom.Document document = new Dom.Document();
            document.load(EncodingUtil.base64Decode(payload.replaceAll('\\s', '')).toString());
            root = document.getRootElement();
        } catch (Exception e) {
            return PayForceWebhookVerification.reject('The verified payload is not readable XML.');
        }

        String kind = childText(root, 'kind');
        Dom.XmlNode subject = root.getChildElement('subject', null);
        Dom.XmlNode txn = subject == null ? null : subject.getChildElement('transaction', null);
        if (String.isBlank(kind) || !kind.startsWith('transaction_') || txn == null) {
            return PayForceWebhookVerification.dropQuietly(
                'Not a Braintree transaction notification (' + kind + '). Nothing was acted on.'
            );
        }

        String legacyId = childText(txn, 'id');
        if (String.isBlank(legacyId)) {
            return PayForceWebhookVerification.reject('The verified notification names no transaction.');
        }
        String status = childText(txn, 'status');

        return PayForceWebhookVerification.trust(JSON.serialize(new Map<String, Object>{
            'notificationId' => 'braintree:' + kind + ':' + legacyId + ':' + childText(root, 'timestamp'),
            'eventType' => kind,
            'merchantId' => String.valueOf(owner.Merchant__c),
            'transaction' => new Map<String, Object>{
                'transId' => legacyId,
                'graphQlId' => PayForceBraintreeAdapter.graphQlIdFor(legacyId),
                'status' => status,
                'amount' => childText(txn, 'amount'),
                'paymentInstrumentType' => childText(txn, 'payment-instrument-type')
            }
        }));
    }

    /**
     * The answer to Braintree's GET bt_challenge, or null when no active connection holds keys to answer with.
     * Answered with the default connection's key pair; Braintree only checks that it is a key pair it knows.
     */
    public static String challengeResponse(String challenge) {
        if (String.isBlank(challenge)) {
            return null;
        }
        List<Gateway_Connection__c> connections = braintreeConnections();
        if (connections.isEmpty()) {
            return null;
        }
        Gateway_Connection__c connection = connections[0];
        return connection.Publishable_Key__c.trim() + '|' + hmacHex(connection.Braintree_Private_Key__c.trim(), challenge);
    }

    // ------------------------------------------------------------------ signature

    /** The active connection whose public key appears in a pair of the signature AND whose private key reproduces its digest. */
    @TestVisible
    private static Gateway_Connection__c connectionFor(String signature, String payload) {
        Map<String, String> digestsByPublicKey = new Map<String, String>();
        for (String pair : signature.split('&')) {
            List<String> parts = pair.split('\\|');
            if (parts.size() == 2) {
                digestsByPublicKey.put(parts[0].trim(), parts[1].trim());
            }
        }
        for (Gateway_Connection__c connection : braintreeConnections()) {
            String claimed = digestsByPublicKey.get(connection.Publishable_Key__c.trim());
            if (claimed != null && constantTimeEquals(claimed, hmacHex(connection.Braintree_Private_Key__c.trim(), payload))) {
                return connection;
            }
        }
        return null;
    }

    /** Braintree's scheme: HMAC-SHA1 keyed on the SHA-1 digest of the private key. */
    @TestVisible
    private static String hmacHex(String privateKey, String message) {
        Blob key = Crypto.generateDigest('SHA1', Blob.valueOf(privateKey));
        return EncodingUtil.convertToHex(Crypto.generateMac('HmacSHA1', Blob.valueOf(message), key));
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
    private static List<Gateway_Connection__c> braintreeConnections() {
        return [
            SELECT Id, Name, Merchant__c, Gateway_Name__c, Publishable_Key__c, Braintree_Private_Key__c
            FROM Gateway_Connection__c
            WHERE Gateway_Name__c = :PayForceBraintreeAdapter.GATEWAY_NAME
              AND Is_Active__c = TRUE
              AND Publishable_Key__c != NULL
              AND Braintree_Private_Key__c != NULL
            ORDER BY Is_Default__c DESC, LastModifiedDate DESC
            LIMIT :MAX_CONNECTIONS
        ];
    }

    // ------------------------------------------------------------------ parsing

    private static Map<String, String> parseForm(String body) {
        Map<String, String> fields = new Map<String, String>();
        if (String.isBlank(body)) {
            return fields;
        }
        for (String pair : body.split('&')) {
            Integer at = pair.indexOf('=');
            if (at < 1) {
                continue;
            }
            fields.put(
                EncodingUtil.urlDecode(pair.substring(0, at), 'UTF-8'),
                EncodingUtil.urlDecode(pair.substring(at + 1), 'UTF-8')
            );
        }
        return fields;
    }

    private static String childText(Dom.XmlNode parent, String name) {
        if (parent == null) {
            return null;
        }
        Dom.XmlNode child = parent.getChildElement(name, null);
        return child == null ? null : child.getText();
    }
}

/**
 * PayForceBraintreeAdapter
 * ------------------------
 * Talks to Braintree's GraphQL API on behalf of PayForceGatewayService. Every call here is one POST
 * to /graphql on the host the connection's Named Credential points at (payments.sandbox.braintree-api.com
 * or payments.braintree-api.com), authenticated with HTTP Basic, public key : private key.
 *
 * WHY THE KEYS ARE READ FROM THE CONNECTION AND NOT RESOLVED BY THE NAMED CREDENTIAL
 *   Same reason as PayPal and Authorize.Net: the key pair has to be combined into one Authorization header
 *   by Apex, and the encrypted credential store will not hand a value back to Apex. The Named Credential
 *   still decides WHERE the call goes (and that the org is allowed to make it); the keys come from
 *   Publishable_Key__c (the Public Key, entered on the connection form) and Braintree_Private_Key__c (kept\n *   beside the vault by Config Hub's Keys & Secrets).
 *
 * THE CARD NEVER REACHES THIS CLASS
 *   Braintree Hosted Fields (cards) and the us-bank-account component (ACH) turn what the payer typed into a
 *   single-use payment method NONCE inside Braintree's own iframes. Apex only ever sees that nonce, which is
 *   passed as GraphQL's paymentMethodId.
 *
 * WHAT A TRANSACTION TOKEN IS HERE
 *   The GraphQL transaction id (what every mutation below takes), stored on Payment__c.Gateway_Transaction_Token__c.
 *   Braintree's webhooks name the transaction by its legacy id instead; see graphQlIdFor for the mapping.
 *
 * DECLINES ARE NOT EXCEPTIONS
 *   A card Braintree refuses comes back as a transaction whose status is not one of the accepted ones. That is an
 *   AuthResult with success false, exactly as a Stripe decline is. An exception means the request could not even
 *   be attempted (no keys, no Named Credential, no network).
 */
public with sharing class PayForceBraintreeAdapter {

    /** Public so PayForceGatewayService and PayForceAutoCapture can recognise this gateway without a literal of their own. */
    public static final String GATEWAY_NAME = 'Braintree';

    private static final String CALLOUT_PREFIX = 'callout:';
    private static final String GRAPHQL_PATH = '/graphql';
    private static final String BRAINTREE_VERSION = '2019-01-01';
    private static final String HTTP_POST = 'POST';
    private static final Integer CALLOUT_TIMEOUT_MS = 60000;
    private static final Integer RESPONSE_CODE_MAX_LENGTH = 50;
    private static final Integer ERROR_MESSAGE_MAX_LENGTH = 32768;
    private static final Integer TRANSACTION_TOKEN_MAX_LENGTH = 255;

    /** GraphQL ids are base64("transaction_" + legacyId); legacy ids are what webhooks and the Braintree dashboard show. */
    private static final String TRANSACTION_ID_PREFIX = 'transaction_';

    public static final String STATUS_AUTHORIZED = 'AUTHORIZED';

    private static final Set<String> CHARGE_ACCEPTED = new Set<String>{
        'SUBMITTED_FOR_SETTLEMENT', 'SETTLEMENT_PENDING', 'SETTLING', 'SETTLED'
    };

    /**
     * Braintree refunds only what has settled, usually the next day. Until then the whole payment can be
     * cancelled, but part of it cannot be returned, and the raw error does not say either of those things.
     */
    @TestVisible
    private static final String NOT_SETTLED_PARTIAL_MESSAGE =
        'Braintree can only refund part of a payment once it has settled, usually the next day. ' +
        'Until then you can refund the full amount, which cancels the payment, or try again after it settles.';

    private static final String PUBLIC_KEY_MISSING_MESSAGE =
        'This Braintree connection has no Public Key saved. Type it in the Public Key box on the connection and save the ' +
        'connection, then try again.';

    private static final String PRIVATE_KEY_MISSING_MESSAGE =
        'This Braintree connection has no Private Key saved. Enter it in Config Hub, Keys & Secrets, and save it, then try again.';

    public class BraintreeException extends Exception {
    }

    /** What the checkout page needs to start Braintree's browser SDK. */
    public class ClientTokenResult {
        @AuraEnabled public Boolean success;
        @AuraEnabled public String clientToken;
        @AuraEnabled public String errorMessage;
    }

    // ================================================================================
    // CLIENT TOKEN
    // ================================================================================

    /**
     * Asks Braintree for a client token, which is what braintree.client.create needs in the payer's
     * browser. It identifies the merchant to Braintree's own iframes and carries no secret: it cannot
     * move money, only tokenize.
     */
    public static ClientTokenResult clientToken(Gateway_Connection__c gateway) {
        ClientTokenResult result = new ClientTokenResult();
        result.success = false;
        try {
            Map<String, Object> body = graphql(
                gateway, 'mutation CreateClientToken { createClientToken { clientToken } }', null
            );
            Map<String, Object> data = asMap(body.get('data'));
            Map<String, Object> created = data == null ? null : asMap(data.get('createClientToken'));
            String token = created == null ? null : text(created.get('clientToken'));
            if (String.isBlank(token)) {
                result.errorMessage = firstErrorMessage(body, 'Braintree did not return a client token.');
                return result;
            }
            result.success = true;
            result.clientToken = token;
        } catch (BraintreeException e) {
            result.errorMessage = e.getMessage();
        }
        return result;
    }

    // ================================================================================
    // PAYMENT
    // ================================================================================

    /**
     * Holds funds on a card nonce (authorizePaymentMethod). Success means AUTHORIZED: the money is held,
     * not taken - PayForceAutoCapture takes it next, the same two steps Stripe and Authorize.Net use.
     */
    public static PayForceGatewayService.AuthResult authorize(
        Gateway_Connection__c gateway, String nonce, Decimal amount, String currencyCode
    ) {
        return transactionMutation(
            gateway, 'authorizePaymentMethod', 'AuthorizePaymentMethodInput', nonce, amount, currencyCode,
            new Set<String>{ STATUS_AUTHORIZED }
        );
    }

    /**
     * Takes money in one step on a nonce (chargePaymentMethod) - authorise and submit for settlement together.
     * The only way a bank debit works: ACH has no held-but-not-taken state, so a successful answer means the
     * debit was ACCEPTED FOR PROCESSING (SETTLEMENT_PENDING), not that the money has arrived. It can still
     * be returned a few business days later; Braintree's transaction_settled / transaction_settlement_declined
     * webhooks report which (see PayForceBraintreeWebhookHandler).
     */
    public static PayForceGatewayService.AuthResult charge(
        Gateway_Connection__c gateway, String nonce, Decimal amount, String currencyCode
    ) {
        return transactionMutation(
            gateway, 'chargePaymentMethod', 'ChargePaymentMethodInput', nonce, amount, currencyCode, CHARGE_ACCEPTED
        );
    }

    private static PayForceGatewayService.AuthResult transactionMutation(
        Gateway_Connection__c gateway, String mutationName, String inputType, String nonce,
        Decimal amount, String currencyCode, Set<String> acceptedStatuses
    ) {
        PayForceGatewayService.AuthResult result = new PayForceGatewayService.AuthResult();
        result.success = false;

        Map<String, Object> transactionInput = new Map<String, Object>{
            'amount' => amount.setScale(2, System.RoundingMode.HALF_UP).toPlainString()
        };
        String merchantAccountId = merchantAccountIdFor(gateway);
        if (String.isNotBlank(merchantAccountId)) {
            transactionInput.put('merchantAccountId', merchantAccountId);
        }

        String query = 'mutation Transact($input: ' + inputType + '!) { ' + mutationName + '(input: $input) { ' +
            'transaction { id legacyId status amount { value currencyIsoCode } } } }';

        Map<String, Object> body;
        try {
            body = graphql(gateway, query, new Map<String, Object>{
                'input' => new Map<String, Object>{ 'paymentMethodId' => nonce, 'transaction' => transactionInput }
            });
        } catch (BraintreeException e) {
            result.responseCode = 'REQUEST_FAILED';
            result.errorMessage = e.getMessage();
            return result;
        }

        Map<String, Object> data = asMap(body.get('data'));
        Map<String, Object> payload = data == null ? null : asMap(data.get(mutationName));
        Map<String, Object> txn = payload == null ? null : asMap(payload.get('transaction'));
        if (txn == null) {
            // Nothing was attempted: a spent or malformed nonce, a bad merchant account id, a validation rule.
            result.responseCode = 'REQUEST_REJECTED';
            result.errorMessage = truncate(firstErrorMessage(body, 'Braintree refused the request.'), ERROR_MESSAGE_MAX_LENGTH);
            return result;
        }

        String status = text(txn.get('status'));
        result.responseCode = truncate(status, RESPONSE_CODE_MAX_LENGTH);
        result.transactionToken = truncate(text(txn.get('id')), TRANSACTION_TOKEN_MAX_LENGTH);

        if (!acceptedStatuses.contains(status)) {
            result.errorMessage = declineMessageFor(status);
            return result;
        }

        /*
         * Braintree bills in the currency of the merchant account the charge lands on, and a transaction
         * has no currency field of its own to ask for. A merchant account that settles in a different
         * currency than this payment asked for would take the right NUMBER in the wrong CURRENCY - so
         * the answer is checked and a mismatch is undone on the spot rather than left to be noticed.
         */
        Map<String, Object> amountNode = asMap(txn.get('amount'));
        String billedIn = amountNode == null ? null : text(amountNode.get('currencyIsoCode'));
        if (String.isNotBlank(billedIn) && String.isNotBlank(currencyCode) && !billedIn.equalsIgnoreCase(currencyCode)) {
            reverseQuietly(gateway, result.transactionToken);
            result.success = false;
            result.responseCode = 'CURRENCY_MISMATCH';
            result.errorMessage = 'This Braintree merchant account settles in ' + billedIn + ', but this payment is in ' +
                currencyCode + '. The payment was cancelled. Set a Merchant Account ID that settles in ' +
                currencyCode + ' in Config Hub.';
            return result;
        }

        result.success = true;
        return result;
    }

    // ================================================================================
    // CAPTURE, REFUND
    // ================================================================================

    /**
     * Takes what authorize() is holding (captureTransaction). The whole authorised amount: a hold is
     * captured in full by every flow here, and Braintree defaults to exactly that.
     */
    public static PayForceGatewayService.AuthResult capture(Gateway_Connection__c gateway, String transactionToken) {
        PayForceGatewayService.AuthResult result = new PayForceGatewayService.AuthResult();
        result.success = false;
        result.transactionToken = transactionToken;
        try {
            Map<String, Object> body = graphql(
                gateway,
                'mutation Capture($input: CaptureTransactionInput!) { captureTransaction(input: $input) { ' +
                    'transaction { id status } } }',
                new Map<String, Object>{ 'input' => new Map<String, Object>{ 'transactionId' => transactionToken } }
            );
            Map<String, Object> data = asMap(body.get('data'));
            Map<String, Object> payload = data == null ? null : asMap(data.get('captureTransaction'));
            Map<String, Object> txn = payload == null ? null : asMap(payload.get('transaction'));
            if (txn == null) {
                result.responseCode = 'REQUEST_REJECTED';
                result.errorMessage = truncate(firstErrorMessage(body, 'Braintree refused the capture.'), ERROR_MESSAGE_MAX_LENGTH);
                return result;
            }
            String status = text(txn.get('status'));
            result.responseCode = truncate(status, RESPONSE_CODE_MAX_LENGTH);
            result.success = CHARGE_ACCEPTED.contains(status);
            if (!result.success) {
                result.errorMessage = 'Braintree did not capture this transaction (status ' + status + ').';
            }
        } catch (BraintreeException e) {
            result.responseCode = 'REQUEST_FAILED';
            result.errorMessage = e.getMessage();
        }
        return result;
    }

    /**
     * Returns money for a transaction. Braintree refunds only SETTLED transactions; one still unsettled can
     * only be voided, and a void cancels the WHOLE transaction. So when the refund is refused as "not settled
     * yet", it falls back to a void only if the amount asked for is the full amount - a partial refund is
     * never allowed to quietly become a full one.
     */
    public static PayForceGatewayService.AuthResult refund(
        Gateway_Connection__c gateway, String transactionToken, Decimal amount
    ) {
        PayForceGatewayService.AuthResult result = new PayForceGatewayService.AuthResult();
        result.success = false;
        String requested = amount.setScale(2, System.RoundingMode.HALF_UP).toPlainString();
        try {
            Map<String, Object> body = graphql(
                gateway,
                'mutation Refund($input: RefundTransactionInput!) { refundTransaction(input: $input) { ' +
                    'refund { id status amount { value } } } }',
                new Map<String, Object>{ 'input' => new Map<String, Object>{
                    'transactionId' => transactionToken,
                    'refund' => new Map<String, Object>{ 'amount' => requested }
                } }
            );
            Map<String, Object> data = asMap(body.get('data'));
            Map<String, Object> payload = data == null ? null : asMap(data.get('refundTransaction'));
            Map<String, Object> refund = payload == null ? null : asMap(payload.get('refund'));
            if (refund != null) {
                result.success = true;
                result.transactionToken = truncate(text(refund.get('id')), TRANSACTION_TOKEN_MAX_LENGTH);
                result.responseCode = truncate(text(refund.get('status')), RESPONSE_CODE_MAX_LENGTH);
                return result;
            }

            String reason = firstErrorMessage(body, 'Braintree refused the refund.');
            if (reason.toLowerCase().contains('settle')) {
                if (isFullAmount(gateway, transactionToken, requested)) {
                    PayForceGatewayService.AuthResult voided = reverse(gateway, transactionToken);
                    if (voided.success == true) {
                        return voided;
                    }
                    reason = voided.errorMessage == null ? reason : voided.errorMessage;
                } else {
                    reason = NOT_SETTLED_PARTIAL_MESSAGE;
                }
            }
            result.responseCode = 'REQUEST_REJECTED';
            result.errorMessage = truncate(reason, ERROR_MESSAGE_MAX_LENGTH);
        } catch (BraintreeException e) {
            result.responseCode = 'REQUEST_FAILED';
            result.errorMessage = e.getMessage();
        }
        return result;
    }

    /** reverseTransaction: Braintree voids a transaction not yet settled, and refunds one that has. Whole amount only. */
    private static PayForceGatewayService.AuthResult reverse(Gateway_Connection__c gateway, String transactionToken) {
        PayForceGatewayService.AuthResult result = new PayForceGatewayService.AuthResult();
        result.success = false;
        try {
            Map<String, Object> body = graphql(
                gateway,
                'mutation Reverse($input: ReverseTransactionInput!) { reverseTransaction(input: $input) { ' +
                    'reversal { ... on Transaction { id status } ... on Refund { id status } } } }',
                new Map<String, Object>{ 'input' => new Map<String, Object>{ 'transactionId' => transactionToken } }
            );
            Map<String, Object> data = asMap(body.get('data'));
            Map<String, Object> payload = data == null ? null : asMap(data.get('reverseTransaction'));
            Map<String, Object> reversal = payload == null ? null : asMap(payload.get('reversal'));
            if (reversal == null) {
                result.responseCode = 'REQUEST_REJECTED';
                result.errorMessage = truncate(firstErrorMessage(body, 'Braintree refused the reversal.'), ERROR_MESSAGE_MAX_LENGTH);
                return result;
            }
            result.success = true;
            result.transactionToken = truncate(text(reversal.get('id')), TRANSACTION_TOKEN_MAX_LENGTH);
            result.responseCode = truncate(text(reversal.get('status')), RESPONSE_CODE_MAX_LENGTH);
        } catch (BraintreeException e) {
            result.responseCode = 'REQUEST_FAILED';
            result.errorMessage = e.getMessage();
        }
        return result;
    }

    /** Best effort, used to undo a charge that landed in the wrong currency. Nothing here may throw. */
    private static void reverseQuietly(Gateway_Connection__c gateway, String transactionToken) {
        try {
            reverse(gateway, transactionToken);
        } catch (Exception e) {
            System.debug(LoggingLevel.ERROR, 'Could not reverse Braintree transaction after a currency mismatch: ' + e.getMessage());
        }
    }

    /** True when the transaction's own amount equals what is being refunded, or when that cannot be told (it then errs on refusing). */
    private static Boolean isFullAmount(Gateway_Connection__c gateway, String transactionToken, String requested) {
        try {
            Map<String, Object> body = graphql(
                gateway,
                'query Amount($id: ID!) { node(id: $id) { ... on Transaction { amount { value } } } }',
                new Map<String, Object>{ 'id' => transactionToken }
            );
            Map<String, Object> data = asMap(body.get('data'));
            Map<String, Object> node = data == null ? null : asMap(data.get('node'));
            Map<String, Object> amountNode = node == null ? null : asMap(node.get('amount'));
            String value = amountNode == null ? null : text(amountNode.get('value'));
            return String.isNotBlank(value) && Decimal.valueOf(value).setScale(2) == Decimal.valueOf(requested).setScale(2);
        } catch (Exception e) {
            return false;
        }
    }

    // ================================================================================
    // CONNECTION TEST
    // ================================================================================

    /** Braintree's own `ping` query: answers "pong" only to a request carrying a valid key pair. No money moves. */
    public static PayForceGatewayService.AuthResult ping(Gateway_Connection__c gateway) {
        PayForceGatewayService.AuthResult result = new PayForceGatewayService.AuthResult();
        result.success = false;
        try {
            Map<String, Object> body = graphql(gateway, 'query Ping { ping }', null);
            Map<String, Object> data = asMap(body.get('data'));
            if (data != null && 'pong'.equalsIgnoreCase(text(data.get('ping')))) {
                result.success = true;
                result.responseCode = '200';
                return result;
            }
            result.responseCode = 'REQUEST_REJECTED';
            result.errorMessage = firstErrorMessage(body, 'Braintree did not answer the connection test.');
        } catch (BraintreeException e) {
            result.responseCode = 'REQUEST_FAILED';
            result.errorMessage = e.getMessage();
        }
        return result;
    }

    // ================================================================================
    // CHECKOUT SUPPORT
    // ================================================================================

    /** The only payment methods this integration offers payers on Braintree. Everything else is dropped from the chip row. */
    private static final Set<String> SUPPORTED_METHODS = new Set<String>{ 'Credit Card', 'Debit Card', 'ACH' };

    /**
     * The chip row for a Braintree checkout: whatever the merchant enabled, narrowed to cards and ACH. A
     * stale Apple Pay or UPI row left over from an earlier gateway must never reach a Braintree payer, who
     * would pick it and find nothing to pay with.
     */
    public static List<String> supportedMethodsOf(List<String> enabled) {
        List<String> kept = new List<String>();
        if (enabled == null) {
            return kept;
        }
        for (String method : enabled) {
            if (SUPPORTED_METHODS.contains(method)) {
                kept.add(method);
            }
        }
        return kept;
    }

    // ================================================================================
    // WEBHOOK SUPPORT
    // ================================================================================

    /** Braintree names a transaction by legacy id in a webhook; every mutation here wants the GraphQL id. */
    public static String graphQlIdFor(String legacyId) {
        return String.isBlank(legacyId) ? null : EncodingUtil.base64Encode(Blob.valueOf(TRANSACTION_ID_PREFIX + legacyId.trim()));
    }

    // ================================================================================
    // TRANSPORT
    // ================================================================================

    private static Map<String, Object> graphql(Gateway_Connection__c gateway, String query, Map<String, Object> variables) {
        if (gateway == null || String.isBlank(gateway.Publishable_Key__c)) {
            throw new BraintreeException(PUBLIC_KEY_MISSING_MESSAGE);
        }
        if (String.isBlank(gateway.Braintree_Private_Key__c)) {
            throw new BraintreeException(PRIVATE_KEY_MISSING_MESSAGE);
        }
        String namedCredential = gateway.Named_Credential_API_Name__c;
        if (String.isBlank(namedCredential) || !Pattern.matches('^[A-Za-z][A-Za-z0-9_]*$', namedCredential)) {
            throw new BraintreeException('The Braintree connection has no valid Named Credential configured, so no callout can be made.');
        }

        Map<String, Object> payload = new Map<String, Object>{ 'query' => query };
        if (variables != null) {
            payload.put('variables', variables);
        }

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredential + GRAPHQL_PATH);
        request.setMethod(HTTP_POST);
        request.setHeader(
            'Authorization',
            'Basic ' + EncodingUtil.base64Encode(Blob.valueOf(
                gateway.Publishable_Key__c.trim() + ':' + gateway.Braintree_Private_Key__c.trim()
            ))
        );
        request.setHeader('Braintree-Version', BRAINTREE_VERSION);
        request.setHeader('Content-Type', 'application/json');
        request.setTimeout(CALLOUT_TIMEOUT_MS);
        request.setBody(JSON.serialize(payload));

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            throw new BraintreeException('Could not reach Braintree: ' + e.getMessage());
        }
        if (response.getStatusCode() == 401 || response.getStatusCode() == 403) {
            throw new BraintreeException(
                'Braintree did not accept this Public Key / Private Key (HTTP ' + response.getStatusCode() + '). ' +
                'Check them in Config Hub, Keys & Secrets.'
            );
        }
        Map<String, Object> body = asMap(parse(response.getBody()));
        if (body == null) {
            throw new BraintreeException('Braintree returned an unreadable response (HTTP ' + response.getStatusCode() + ').');
        }
        return body;
    }

    /**
     * The merchant account a charge should land on, from Merchant_Account_ID__c. Read in SYSTEM_MODE: the
     * checkout resolves the connection as a Guest or Community user who has no business reading that field,
     * but picking the right settlement account is exactly what must not depend on who is paying.
     */
    private static String merchantAccountIdFor(Gateway_Connection__c gateway) {
        if (gateway == null || gateway.Id == null) {
            return null;
        }
        List<Gateway_Connection__c> rows = [
            SELECT Merchant_Account_ID__c FROM Gateway_Connection__c WHERE Id = :gateway.Id WITH SYSTEM_MODE LIMIT 1
        ];
        return rows.isEmpty() ? null : rows[0].Merchant_Account_ID__c;
    }

    private static String declineMessageFor(String status) {
        if (status == 'PROCESSOR_DECLINED') {
            return 'The payment was declined. Please try another card.';
        }
        if (status == 'GATEWAY_REJECTED') {
            return 'The payment was rejected. Please check the details or try another card.';
        }
        if (status == 'SETTLEMENT_DECLINED') {
            return 'The bank declined this payment.';
        }
        return 'Braintree did not approve this transaction (' + status + ').';
    }

    private static String firstErrorMessage(Map<String, Object> body, String fallback) {
        Object errors = body == null ? null : body.get('errors');
        if (errors instanceof List<Object> && !((List<Object>) errors).isEmpty()) {
            Object first = ((List<Object>) errors)[0];
            String message = (first instanceof Map<String, Object>) ? text(((Map<String, Object>) first).get('message')) : null;
            if (String.isNotBlank(message)) {
                return message;
            }
        }
        return fallback;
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

    private static String truncate(String value, Integer maxLength) {
        if (value == null || value.length() <= maxLength) {
            return value;
        }
        return value.substring(0, maxLength);
    }
}

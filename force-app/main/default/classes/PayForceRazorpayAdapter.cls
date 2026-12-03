/**
 * PayForceRazorpayAdapter
 * -----------------------
 * Talks to Razorpay's REST API on behalf of PayForceGatewayService. Every call is made to the host the
 * connection's Named Credential points at (https://api.razorpay.com - Razorpay serves test and live keys
 * from the one host, the key itself decides which) and is authenticated with HTTP Basic, Key ID : Key Secret.
 *
 * HOW A RAZORPAY PAYMENT WORKS, AND WHY IT HAS NO TOKEN STEP
 *   Stripe, Authorize.Net and Braintree hand this app a single-use token for a card the payer typed into the
 *   gateway's own fields. Razorpay has no embedded card fields: its Standard Checkout is a window the
 *   payer pays in (cards, UPI, netbanking, wallets, whatever the account offers), opened over this same
 *   page. So the flow is order-shaped, like PayPal's:
 *     1. createOrder   - the server opens an Order for this link's amount. The amount is decided HERE,
 *                        from the link, never by the browser.
 *     2. the payer pays in Razorpay's window, which hands the page back an order id, a payment id and a
 *        signature.
 *     3. confirm       - the server checks that signature, asks Razorpay what the order and payment really
 *                        are, takes the money if Razorpay only authorised it, and answers.
 *   What the browser reports is never trusted on its own: the signature proves Razorpay issued it, and the
 *   server-side lookups prove it is for THIS link's order, amount and currency.
 *
 * WHY THE KEYS ARE READ FROM THE CONNECTION AND NOT RESOLVED BY THE NAMED CREDENTIAL
 *   Same reason as Braintree and PayPal: the pair is combined into one Authorization header by Apex, and the
 *   encrypted credential store will not hand a value back to Apex. The Named Credential still decides WHERE
 *   the call goes; the keys come from Publishable_Key__c (the Key ID, public by design - it is also what
 *   Razorpay Checkout needs in the payer's browser) and Razorpay_Key_Secret__c.
 *
 * DECLINES ARE NOT EXCEPTIONS
 *   A payment Razorpay refuses comes back as an AuthResult with success false. An exception means the request
 *   could not even be attempted (no keys, no Named Credential, no network).
 *
 * UNVERIFIED AGAINST A LIVE ACCOUNT (written from Razorpay's published API, flagged rather than assumed):
 *   the exact fields of an order/payment answer beyond those read below, whether the account has the
 *   currency of a link enabled (Razorpay needs international payments switched on for anything but INR), and
 *   the account's capture setting. Capture is handled both ways: a payment that is already captured is
 *   accepted, one that is only authorised is captured here.
 */
public with sharing class PayForceRazorpayAdapter {

    /** Public so PayForceGatewayService and the checkout controllers can recognise this gateway without a literal of their own. */
    public static final String GATEWAY_NAME = 'Razorpay';

    private static final String CALLOUT_PREFIX = 'callout:';
    private static final String HTTP_GET = 'GET';
    private static final String HTTP_POST = 'POST';
    private static final Integer CALLOUT_TIMEOUT_MS = 60000;
    private static final Integer RESPONSE_CODE_MAX_LENGTH = 50;
    private static final Integer ERROR_MESSAGE_MAX_LENGTH = 32768;
    private static final Integer TRANSACTION_TOKEN_MAX_LENGTH = 255;
    /** Razorpay's own limit on an order's receipt. */
    private static final Integer RECEIPT_MAX_LENGTH = 40;

    /** Ids that go into a URL path: letters, digits and underscores only, so nothing can add a segment or a query. */
    private static final Pattern RAZORPAY_ID = Pattern.compile('^[A-Za-z0-9_]{1,64}$');

    public static final String STATUS_CAPTURED = 'captured';
    public static final String STATUS_AUTHORIZED = 'authorized';

    /** Currencies Razorpay bills in whole units (no minor unit). */
    private static final Set<String> ZERO_DECIMAL = new Set<String>{
        'BIF', 'CLP', 'DJF', 'GNF', 'JPY', 'KMF', 'KRW', 'MGA', 'PYG', 'RWF', 'UGX', 'VND', 'VUV', 'XAF', 'XOF', 'XPF'
    };
    /** Currencies with three decimal places. */
    private static final Set<String> THREE_DECIMAL = new Set<String>{ 'BHD', 'IQD', 'JOD', 'KWD', 'LYD', 'OMR', 'TND' };

    private static final String KEY_ID_MISSING_MESSAGE =
        'This Razorpay connection has no Key ID saved. Type it in the Key ID box on the connection and save the ' +
        'connection, then try again.';

    private static final String KEY_SECRET_MISSING_MESSAGE =
        'This Razorpay connection has no Key Secret saved. Enter it in Config Hub, Keys & Secrets, and save it, then try again.';

    @TestVisible
    private static final String SIGNATURE_MISMATCH_MESSAGE =
        'The payment could not be verified, so it was not recorded. If money left your account, contact the merchant with your payment reference.';

    @TestVisible
    private static final String ORDER_MISMATCH_MESSAGE =
        'This payment does not match the amount or order for this link, so it was not recorded.';

    public class RazorpayException extends Exception {
    }

    /** What the checkout page needs to open Razorpay's payment window. */
    public class OrderResult {
        @AuraEnabled public Boolean success;
        @AuraEnabled public String orderId;
        /** The Key ID - public by design, the page hands it to Razorpay Checkout as `key`. */
        @AuraEnabled public String keyId;
        /** The amount in the currency's smallest unit (paise, cents), exactly as the order holds it. */
        @AuraEnabled public Long amountMinor;
        @AuraEnabled public String currencyCode;
        @AuraEnabled public String errorMessage;
    }

    // ================================================================================
    // AMOUNTS
    // ================================================================================

    /** The amount in the currency's smallest unit, as Razorpay wants it (an integer). */
    public static Long toMinorUnits(Decimal amount, String currencyCode) {
        if (amount == null) {
            return null;
        }
        String code = String.isBlank(currencyCode) ? 'USD' : currencyCode.trim().toUpperCase();
        Integer places = ZERO_DECIMAL.contains(code) ? 0 : (THREE_DECIMAL.contains(code) ? 3 : 2);
        Decimal scaled = amount.setScale(places, System.RoundingMode.HALF_UP);
        for (Integer i = 0; i < places; i++) {
            scaled = scaled * 10;
        }
        return scaled.longValue();
    }

    // ================================================================================
    // ORDER
    // ================================================================================

    /**
     * Opens a Razorpay Order for one payment link.
     *
     * @param receipt the link's own name, kept on the order so confirm can prove a payment belongs to THIS
     *                link and not to some other order of the same amount.
     */
    public static OrderResult createOrder(
        Gateway_Connection__c gateway, Decimal amount, String currencyCode, String receipt
    ) {
        OrderResult result = new OrderResult();
        result.success = false;
        try {
            Long minor = toMinorUnits(amount, currencyCode);
            if (minor == null || minor <= 0) {
                result.errorMessage = 'This link has no amount to charge.';
                return result;
            }
            String code = String.isBlank(currencyCode) ? 'USD' : currencyCode.trim().toUpperCase();
            String safeReceipt = truncate(String.isBlank(receipt) ? null : receipt.trim(), RECEIPT_MAX_LENGTH);

            Map<String, Object> payload = new Map<String, Object>{
                'amount' => minor,
                'currency' => code
            };
            if (String.isNotBlank(safeReceipt)) {
                payload.put('receipt', safeReceipt);
            }
            HttpResponse response = send(gateway, HTTP_POST, '/v1/orders', JSON.serialize(payload));
            Map<String, Object> body = asMap(parse(response.getBody()));
            String orderId = body == null ? null : text(body.get('id'));
            if (response.getStatusCode() >= 300 || String.isBlank(orderId)) {
                result.errorMessage = errorDescription(body, 'Razorpay did not open an order for this payment.');
                return result;
            }
            result.success = true;
            result.orderId = orderId;
            result.keyId = gateway.Publishable_Key__c.trim();
            result.amountMinor = minor;
            result.currencyCode = code;
        } catch (RazorpayException e) {
            result.errorMessage = e.getMessage();
        }
        return result;
    }

    // ================================================================================
    // CONFIRM
    // ================================================================================

    /**
     * Checks a payment Razorpay Checkout reported, and takes the money if only a hold exists.
     *
     * Four independent facts must hold before anything is recorded as paid:
     *   1. the signature is Razorpay's (HMAC-SHA256 over "order_id|payment_id", keyed on the Key Secret);
     *   2. the order is the one opened for this link (receipt) and holds the amount this link asks for;
     *   3. the payment belongs to that order and is for the same amount and currency;
     *   4. the payment is captured, or can be captured now.
     * The amount and currency come from the caller (the link), never from the browser.
     */
    public static PayForceGatewayService.AuthResult confirm(
        Gateway_Connection__c gateway, String orderId, String paymentId, String signature,
        Decimal expectedAmount, String expectedCurrency, String expectedReceipt
    ) {
        PayForceGatewayService.AuthResult result = new PayForceGatewayService.AuthResult();
        result.success = false;
        try {
            requireKeys(gateway);
            if (String.isBlank(orderId) || String.isBlank(paymentId) || String.isBlank(signature)
                || !RAZORPAY_ID.matcher(orderId.trim()).matches() || !RAZORPAY_ID.matcher(paymentId.trim()).matches()) {
                return reject(result, 'SIGNATURE_MISMATCH', SIGNATURE_MISMATCH_MESSAGE);
            }
            String order = orderId.trim();
            String payment = paymentId.trim();

            if (!verifySignature(order, payment, signature.trim(), gateway.Razorpay_Key_Secret__c.trim())) {
                return reject(result, 'SIGNATURE_MISMATCH', SIGNATURE_MISMATCH_MESSAGE);
            }
            return verifyPayment(gateway, order, payment, expectedAmount, expectedCurrency, expectedReceipt, result);
        } catch (RazorpayException e) {
            result.responseCode = 'REQUEST_FAILED';
            result.errorMessage = e.getMessage();
        }
        return result;
    }

    /**
     * As confirm, for a payment the browser never reported - one a Razorpay webhook announced. There is no
     * checkout signature to check here: the webhook's own HMAC (PayForceRazorpayWebhookVerifier) has already
     * proved Razorpay sent the news, and everything else is asked of Razorpay's API directly, exactly as confirm
     * does - the order's receipt, amount and currency, and the payment's order, amount, currency and status.
     */
    public static PayForceGatewayService.AuthResult confirmFromWebhook(
        Gateway_Connection__c gateway, String orderId, String paymentId,
        Decimal expectedAmount, String expectedCurrency, String expectedReceipt
    ) {
        PayForceGatewayService.AuthResult result = new PayForceGatewayService.AuthResult();
        result.success = false;
        try {
            requireKeys(gateway);
            if (String.isBlank(orderId) || String.isBlank(paymentId)
                || !RAZORPAY_ID.matcher(orderId.trim()).matches() || !RAZORPAY_ID.matcher(paymentId.trim()).matches()) {
                return reject(result, 'REQUEST_REJECTED', 'The webhook named no usable order or payment.');
            }
            return verifyPayment(
                gateway, orderId.trim(), paymentId.trim(), expectedAmount, expectedCurrency, expectedReceipt, result
            );
        } catch (RazorpayException e) {
            result.responseCode = 'REQUEST_FAILED';
            result.errorMessage = e.getMessage();
        }
        return result;
    }

    /** What Razorpay says an order is. The receipt is how a webhook finds the link it belongs to. */
    public class OrderInfo {
        public Boolean found = false;
        public String receipt;
        public String currencyCode;
        public Long amountMinor;
        public String errorMessage;
    }

    public static OrderInfo fetchOrder(Gateway_Connection__c gateway, String orderId) {
        OrderInfo info = new OrderInfo();
        try {
            requireKeys(gateway);
            if (String.isBlank(orderId) || !RAZORPAY_ID.matcher(orderId.trim()).matches()) {
                info.errorMessage = 'The webhook named no usable order.';
                return info;
            }
            HttpResponse response = send(gateway, HTTP_GET, '/v1/orders/' + orderId.trim(), null);
            Map<String, Object> body = asMap(parse(response.getBody()));
            if (response.getStatusCode() >= 300 || body == null) {
                info.errorMessage = errorDescription(body, 'Razorpay could not confirm this order.');
                return info;
            }
            info.found = true;
            info.receipt = text(body.get('receipt'));
            info.currencyCode = text(body.get('currency'));
            info.amountMinor = body.get('amount') == null ? null : Long.valueOf(String.valueOf(body.get('amount')));
        } catch (RazorpayException e) {
            info.errorMessage = e.getMessage();
        }
        return info;
    }

    /** The order and payment checks, shared by confirm (after its signature check) and confirmFromWebhook. */
    private static PayForceGatewayService.AuthResult verifyPayment(
        Gateway_Connection__c gateway, String order, String payment,
        Decimal expectedAmount, String expectedCurrency, String expectedReceipt,
        PayForceGatewayService.AuthResult result
    ) {
        try {
            String code = String.isBlank(expectedCurrency) ? 'USD' : expectedCurrency.trim().toUpperCase();
            Long expectedMinor = toMinorUnits(expectedAmount, code);

            // The order: opened for this link, for this amount.
            HttpResponse orderResponse = send(gateway, HTTP_GET, '/v1/orders/' + order, null);
            Map<String, Object> orderBody = asMap(parse(orderResponse.getBody()));
            if (orderResponse.getStatusCode() >= 300 || orderBody == null) {
                return reject(result, 'REQUEST_REJECTED', errorDescription(orderBody, 'Razorpay could not confirm this order.'));
            }
            String orderReceipt = text(orderBody.get('receipt'));
            if (!orderMatches(orderBody, expectedMinor, code, expectedReceipt, orderReceipt)) {
                return reject(result, 'ORDER_MISMATCH', ORDER_MISMATCH_MESSAGE);
            }

            // The payment: for that order, the same amount and currency.
            HttpResponse paymentResponse = send(gateway, HTTP_GET, '/v1/payments/' + payment, null);
            Map<String, Object> paymentBody = asMap(parse(paymentResponse.getBody()));
            if (paymentResponse.getStatusCode() >= 300 || paymentBody == null) {
                return reject(result, 'REQUEST_REJECTED', errorDescription(paymentBody, 'Razorpay could not confirm this payment.'));
            }
            if (!order.equals(text(paymentBody.get('order_id')))
                || !amountMatches(paymentBody.get('amount'), expectedMinor)
                || !code.equalsIgnoreCase(text(paymentBody.get('currency')))) {
                return reject(result, 'ORDER_MISMATCH', ORDER_MISMATCH_MESSAGE);
            }
            // Only now is this a payment of THIS link's order. Until here the token is left blank, which is
            // how the caller tells a payment Razorpay refused (worth recording as Failed) from a request
            // that never matched anything (not worth a record at all).
            result.transactionToken = truncate(payment, TRANSACTION_TOKEN_MAX_LENGTH);
            result.paymentMethodLabel = methodLabelFor(paymentBody);

            String status = text(paymentBody.get('status'));
            result.responseCode = truncate(status, RESPONSE_CODE_MAX_LENGTH);
            if (STATUS_AUTHORIZED.equals(status)) {
                // Razorpay only held it (the account's capture setting is manual). Take it now.
                return capture(gateway, payment, expectedMinor, code, result);
            }
            if (!STATUS_CAPTURED.equals(status)) {
                result.errorMessage = declineMessage(paymentBody, status);
                return result;
            }
            result.success = true;
        } catch (RazorpayException e) {
            result.responseCode = 'REQUEST_FAILED';
            result.errorMessage = e.getMessage();
        }
        return result;
    }

    private static PayForceGatewayService.AuthResult capture(
        Gateway_Connection__c gateway, String paymentId, Long minor, String code,
        PayForceGatewayService.AuthResult result
    ) {
        HttpResponse response = send(
            gateway, HTTP_POST, '/v1/payments/' + paymentId + '/capture',
            JSON.serialize(new Map<String, Object>{ 'amount' => minor, 'currency' => code })
        );
        Map<String, Object> body = asMap(parse(response.getBody()));
        String status = body == null ? null : text(body.get('status'));
        if (response.getStatusCode() >= 300 || !STATUS_CAPTURED.equals(status)) {
            result.responseCode = 'CAPTURE_FAILED';
            result.errorMessage = truncate(errorDescription(body, 'Razorpay held this payment but could not capture it.'), ERROR_MESSAGE_MAX_LENGTH);
            return result;
        }
        result.responseCode = truncate(status, RESPONSE_CODE_MAX_LENGTH);
        result.success = true;
        return result;
    }

    private static Boolean orderMatches(
        Map<String, Object> orderBody, Long expectedMinor, String code, String expectedReceipt, String actualReceipt
    ) {
        if (String.isNotBlank(expectedReceipt)
            && !truncate(expectedReceipt.trim(), RECEIPT_MAX_LENGTH).equals(actualReceipt)) {
            return false;
        }
        return amountMatches(orderBody.get('amount'), expectedMinor)
            && code.equalsIgnoreCase(text(orderBody.get('currency')));
    }

    private static Boolean amountMatches(Object reported, Long expectedMinor) {
        if (reported == null || expectedMinor == null) {
            return false;
        }
        try {
            return Long.valueOf(String.valueOf(reported)) == expectedMinor;
        } catch (Exception e) {
            return false;
        }
    }

    // ================================================================================
    // SIGNATURE
    // ================================================================================

    /**
     * Razorpay Checkout's signature: HMAC-SHA256, hex, over "order_id|payment_id", keyed on the Key Secret.
     * Public and pure so the arithmetic can be tested without a callout.
     */
    public static Boolean verifySignature(String orderId, String paymentId, String signature, String keySecret) {
        if (String.isBlank(orderId) || String.isBlank(paymentId) || String.isBlank(signature) || String.isBlank(keySecret)) {
            return false;
        }
        return constantTimeEquals(signature.toLowerCase(), signatureFor(orderId, paymentId, keySecret));
    }

    @TestVisible
    private static String signatureFor(String orderId, String paymentId, String keySecret) {
        return EncodingUtil.convertToHex(
            Crypto.generateMac('HmacSHA256', Blob.valueOf(orderId + '|' + paymentId), Blob.valueOf(keySecret))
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

    // ================================================================================
    // REFUND
    // ================================================================================

    /**
     * Returns money for a captured payment (POST /v1/payments/{id}/refund). Razorpay refunds the whole amount
     * or part of it, more than once up to the captured total, so unlike Braintree no amount is refused here.
     */
    public static PayForceGatewayService.AuthResult refund(
        Gateway_Connection__c gateway, String paymentId, Decimal amount, String currencyCode
    ) {
        PayForceGatewayService.AuthResult result = new PayForceGatewayService.AuthResult();
        result.success = false;
        try {
            requireKeys(gateway);
            if (String.isBlank(paymentId) || !RAZORPAY_ID.matcher(paymentId.trim()).matches()) {
                result.responseCode = 'REQUEST_REJECTED';
                result.errorMessage = 'A Razorpay payment id is required to refund a payment.';
                return result;
            }
            Long minor = toMinorUnits(amount, currencyCode);
            if (minor == null || minor <= 0) {
                result.responseCode = 'REQUEST_REJECTED';
                result.errorMessage = 'A refund amount greater than zero is required.';
                return result;
            }
            HttpResponse response = send(
                gateway, HTTP_POST, '/v1/payments/' + paymentId.trim() + '/refund',
                JSON.serialize(new Map<String, Object>{ 'amount' => minor, 'speed' => 'normal' })
            );
            Map<String, Object> body = asMap(parse(response.getBody()));
            String refundId = body == null ? null : text(body.get('id'));
            if (response.getStatusCode() >= 300 || String.isBlank(refundId)) {
                result.responseCode = 'REQUEST_REJECTED';
                result.errorMessage = truncate(errorDescription(body, 'Razorpay refused the refund.'), ERROR_MESSAGE_MAX_LENGTH);
                return result;
            }
            result.success = true;
            result.transactionToken = truncate(refundId, TRANSACTION_TOKEN_MAX_LENGTH);
            result.responseCode = truncate(text(body.get('status')), RESPONSE_CODE_MAX_LENGTH);
        } catch (RazorpayException e) {
            result.responseCode = 'REQUEST_FAILED';
            result.errorMessage = e.getMessage();
        }
        return result;
    }

    // ================================================================================
    // CONNECTION TEST
    // ================================================================================

    /** Lists one payment: answers 200 only to a request carrying a valid key pair, and moves no money. */
    public static PayForceGatewayService.AuthResult ping(Gateway_Connection__c gateway) {
        PayForceGatewayService.AuthResult result = new PayForceGatewayService.AuthResult();
        result.success = false;
        try {
            HttpResponse response = send(gateway, HTTP_GET, '/v1/payments?count=1', null);
            if (response.getStatusCode() >= 200 && response.getStatusCode() < 300) {
                result.success = true;
                result.responseCode = String.valueOf(response.getStatusCode());
                return result;
            }
            result.responseCode = 'REQUEST_REJECTED';
            result.errorMessage = errorDescription(asMap(parse(response.getBody())), 'Razorpay did not answer the connection test.');
        } catch (RazorpayException e) {
            result.responseCode = 'REQUEST_FAILED';
            result.errorMessage = e.getMessage();
        }
        return result;
    }

    // ================================================================================
    // TRANSPORT
    // ================================================================================

    private static void requireKeys(Gateway_Connection__c gateway) {
        if (gateway == null || String.isBlank(gateway.Publishable_Key__c)) {
            throw new RazorpayException(KEY_ID_MISSING_MESSAGE);
        }
        if (String.isBlank(gateway.Razorpay_Key_Secret__c)) {
            throw new RazorpayException(KEY_SECRET_MISSING_MESSAGE);
        }
    }

    private static HttpResponse send(Gateway_Connection__c gateway, String method, String path, String body) {
        requireKeys(gateway);
        String namedCredential = gateway.Named_Credential_API_Name__c;
        if (String.isBlank(namedCredential) || !Pattern.matches('^[A-Za-z][A-Za-z0-9_]*$', namedCredential)) {
            throw new RazorpayException('The Razorpay connection has no valid Named Credential configured, so no callout can be made.');
        }

        HttpRequest request = new HttpRequest();
        request.setEndpoint(CALLOUT_PREFIX + namedCredential + path);
        request.setMethod(method);
        request.setHeader(
            'Authorization',
            'Basic ' + EncodingUtil.base64Encode(Blob.valueOf(
                gateway.Publishable_Key__c.trim() + ':' + gateway.Razorpay_Key_Secret__c.trim()
            ))
        );
        request.setHeader('Content-Type', 'application/json');
        request.setTimeout(CALLOUT_TIMEOUT_MS);
        if (body != null) {
            request.setBody(body);
        }

        HttpResponse response;
        try {
            response = new Http().send(request);
        } catch (System.CalloutException e) {
            throw new RazorpayException('Could not reach Razorpay: ' + e.getMessage());
        }
        if (response.getStatusCode() == 401 || response.getStatusCode() == 403) {
            throw new RazorpayException(
                'Razorpay did not accept this Key ID / Key Secret (HTTP ' + response.getStatusCode() + '). ' +
                'Check them in Config Hub, Keys & Secrets.'
            );
        }
        return response;
    }

    // ================================================================================
    // HELPERS
    // ================================================================================

    private static PayForceGatewayService.AuthResult reject(
        PayForceGatewayService.AuthResult result, String code, String message
    ) {
        result.success = false;
        result.responseCode = code;
        result.errorMessage = truncate(message, ERROR_MESSAGE_MAX_LENGTH);
        return result;
    }

    /** What the payer paid with, in this app's own picklist vocabulary, or null when Razorpay did not say. */
    @TestVisible
    private static String methodLabelFor(Map<String, Object> payment) {
        String method = text(payment.get('method'));
        if (String.isBlank(method)) {
            return null;
        }
        String lower = method.toLowerCase();
        if (lower == 'card') {
            Map<String, Object> card = asMap(payment.get('card'));
            String type = card == null ? null : text(card.get('type'));
            return 'debit'.equalsIgnoreCase(type) ? 'Debit Card' : 'Credit Card';
        }
        if (lower == 'upi') {
            return 'UPI';
        }
        if (lower == 'netbanking') {
            return 'Net Banking';
        }
        if (lower == 'wallet') {
            return 'Wallet';
        }
        if (lower == 'paylater' || lower == 'emi' || lower == 'cardless_emi') {
            return 'Pay Later';
        }
        return null;
    }

    private static String declineMessage(Map<String, Object> payment, String status) {
        String description = text(payment.get('error_description'));
        if (String.isNotBlank(description)) {
            return truncate(description, ERROR_MESSAGE_MAX_LENGTH);
        }
        if ('failed'.equals(status)) {
            return 'The payment was declined. Please try again or use another payment method.';
        }
        return 'Razorpay has not completed this payment (status ' + status + ').';
    }

    private static String errorDescription(Map<String, Object> body, String fallback) {
        Map<String, Object> error = body == null ? null : asMap(body.get('error'));
        String description = error == null ? null : text(error.get('description'));
        return String.isNotBlank(description) ? description : fallback;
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

/**
 * PayForceGatewayServiceTest
 * --------------------------
 * Covers PayForceGatewayService end to end: gateway resolution, the authorize and capture success
 * paths, a non-2xx failure, the no-active-gateway GatewayException, argument guards, and the
 * defensive response reading that stops a 200-with-a-decline being treated as an authorisation.
 *
 * Every callout test installs PayForceGatewayMock through Test.setMock. All records are built with
 * PayForceTestDataFactory. Every test method asserts.
 *
 * The security tests are the point of this file. They prove the negatives that matter:
 *   - the endpoint is always `callout:<Named Credential>` and never a literal host,
 *   - Apex never sets an Authorization header, because the Named Credential supplies it,
 *   - the request body carries the opaque payment method token and nothing that looks like a PAN,
 *     a CVV or a secret,
 *   - PAN-shaped text coming back from the gateway is scrubbed before it can be persisted.
 */
@isTest
private class PayForceGatewayServiceTest {
    /** Exact contract wording for the missing-gateway failure. */
    private static final String NO_ACTIVE_GATEWAY_MESSAGE = 'No active gateway connection is configured for this merchant.';
    private static final String NO_NAMED_CREDENTIAL_MESSAGE = 'The active gateway connection has no Named Credential configured, so no callout can be made.';
    private static final String BAD_NAMED_CREDENTIAL_MESSAGE = 'The gateway connection must name a Named Credential, not a URL, a path or a query string.';
    private static final String AMOUNT_REQUIRED_MESSAGE = 'A payment amount greater than zero is required for a gateway request.';
    private static final String PAYMENT_METHOD_TOKEN_REQUIRED_MESSAGE = 'An opaque payment method token is required to authorize a payment.';
    private static final String TRANSACTION_TOKEN_REQUIRED_MESSAGE = 'A gateway transaction token is required to capture a payment.';

    private static final String NAMED_CREDENTIAL = 'PayForce_Stripe_Sandbox';
    private static final String AUTHORIZE_ENDPOINT = 'callout:PayForce_Stripe_Sandbox/v1/payments/authorize';
    private static final String CAPTURE_ENDPOINT = 'callout:PayForce_Stripe_Sandbox/v1/payments/capture';

    /** Opaque test tokens. Nothing here is, or resembles, a real instrument. */
    private static final String PAYMENT_METHOD_TOKEN = 'pm_opaque_test_9f2c41ab';
    private static final String TRANSACTION_TOKEN = 'txn_opaque_test_5b7d02ce';

    private static final Decimal AMOUNT = 129.50;

    /** Twelve to nineteen consecutive digits - the shape of a card number. */
    private static final Pattern PAN_SHAPED_DIGIT_RUN = Pattern.compile('[0-9]{12,19}');

    /**
     * A sixteen digit run used only to prove the scrubber fires. It is not a card number and not a
     * published test PAN - it exists to be matched by the redaction regex and thrown away.
     */
    private static final String DIGIT_RUN_TO_SCRUB = '9998887776665555';

    // ---------------------------------------------------------------- helpers

    private static Merchant__c merchantWithActiveGateway() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true);
        return m;
    }

    private static Merchant__c merchantWithNoActiveGateway() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, false);
        return m;
    }

    private static PayForceGatewayMock installMock(Integer statusCode, String body) {
        PayForceGatewayMock mock = new PayForceGatewayMock(statusCode, body);
        Test.setMock(HttpCalloutMock.class, mock);
        return mock;
    }

    // ---------------------------------------------------------------- resolveActiveGateway

    @isTest
    static void resolveActiveGatewayReturnsTheOneActiveConnection() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c dormant = PayForceTestDataFactory.gateway(m, false);
        Gateway_Connection__c live = PayForceTestDataFactory.gateway(m, true);

        // Measured inside the start/stop window, which resets the governor counters, so factory
        // inserts and any trigger work done above cannot contaminate the count.
        Test.startTest();
        Integer queriesBefore = Limits.getQueries();
        Gateway_Connection__c resolved = PayForceGatewayService.resolveActiveGateway(m.Id);
        Integer queriesAfter = Limits.getQueries();
        Test.stopTest();

        System.assertNotEquals(null, resolved, 'An active connection should be returned');
        System.assertEquals(live.Id, resolved.Id, 'The active connection should be the one resolved');
        System.assertNotEquals(dormant.Id, resolved.Id, 'The inactive connection must never be resolved');
        System.assertEquals(true, resolved.Is_Active__c, 'The resolved connection should be active');
        System.assertEquals(
            NAMED_CREDENTIAL,
            resolved.Named_Credential_API_Name__c,
            'The Named Credential API name should be selected, it is what every callout addresses'
        );
        System.assertEquals(
            queriesBefore + 1,
            queriesAfter,
            'resolveActiveGateway should issue exactly one SOQL query'
        );
    }

    @isTest
    static void resolveActiveGatewayThrowsWhenNothingIsActive() {
        Merchant__c m = merchantWithNoActiveGateway();
        Boolean thrown = false;
        String message = null;

        Test.startTest();
        try {
            PayForceGatewayService.resolveActiveGateway(m.Id);
        } catch (PayForceGatewayService.GatewayException e) {
            thrown = true;
            message = e.getMessage();
        }
        Test.stopTest();

        System.assertEquals(true, thrown, 'A merchant with no active connection should raise a GatewayException');
        System.assertEquals(NO_ACTIVE_GATEWAY_MESSAGE, message, 'The contract message must be used verbatim');
    }

    @isTest
    static void resolveActiveGatewayThrowsForANullMerchantIdWithoutQuerying() {
        Boolean thrown = false;
        String message = null;

        Test.startTest();
        Integer queriesBefore = Limits.getQueries();
        try {
            PayForceGatewayService.resolveActiveGateway(null);
        } catch (PayForceGatewayService.GatewayException e) {
            thrown = true;
            message = e.getMessage();
        }
        Integer queriesAfter = Limits.getQueries();
        Test.stopTest();

        System.assertEquals(true, thrown, 'A null merchant id should raise a GatewayException');
        System.assertEquals(NO_ACTIVE_GATEWAY_MESSAGE, message, 'The contract message must be used verbatim');
        System.assertEquals(queriesBefore, queriesAfter, 'A null merchant id should not cost a SOQL query');
    }

    // ---------------------------------------------------------------- authorize, success

    @isTest
    static void authorizeReturnsTheGatewayTokenOnSuccess() {
        Merchant__c m = merchantWithActiveGateway();
        PayForceGatewayMock mock = installMock(
            200,
            '{"approved":true,"transactionToken":"' + TRANSACTION_TOKEN + '","responseCode":"approved"}'
        );

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceGatewayService.authorize(
            m.Id,
            AMOUNT,
            'USD',
            PAYMENT_METHOD_TOKEN
        );
        Test.stopTest();

        System.assertEquals(true, result.success, 'A 200 with an approval should return success true');
        System.assertEquals(TRANSACTION_TOKEN, result.transactionToken, 'The gateway transaction token should be returned');
        System.assertEquals('approved', result.responseCode, 'The declared response code should be returned');
        System.assertEquals(null, result.errorMessage, 'A successful authorisation should carry no error message');
        System.assertEquals(1, mock.callCount, 'authorize should make exactly one callout');
    }

    @isTest
    static void authorizeAddressesTheNamedCredentialAndSendsOnlyTheOpaqueToken() {
        Merchant__c m = merchantWithActiveGateway();
        PayForceGatewayMock mock = installMock(200, '{"approved":true,"transactionToken":"' + TRANSACTION_TOKEN + '"}');

        Test.startTest();
        PayForceGatewayService.authorize(m.Id, AMOUNT, 'usd', PAYMENT_METHOD_TOKEN);
        Test.stopTest();

        System.assertNotEquals(null, mock.lastRequest, 'The mock should have captured the request');
        System.assertEquals(
            AUTHORIZE_ENDPOINT,
            mock.lastRequest.getEndpoint(),
            'The endpoint must be callout: plus the Named Credential plus the authorize path'
        );
        System.assertEquals('POST', mock.lastRequest.getMethod(), 'An authorisation should be a POST');
        System.assertEquals(
            null,
            mock.lastRequest.getHeader('Authorization'),
            'Apex must never set an Authorization header - the Named Credential injects the credential'
        );
        System.assert(
            String.isNotBlank(mock.lastRequest.getHeader('Idempotency-Key')),
            'An idempotency key should be sent so a retried payment is not charged twice'
        );

        String sentBody = mock.lastRequestBody();
        System.assert(sentBody.contains(PAYMENT_METHOD_TOKEN), 'The opaque payment method token should be transmitted');
        System.assert(sentBody.contains('"currency":"USD"'), 'The currency code should be normalised to upper case');
        System.assert(
            !PAN_SHAPED_DIGIT_RUN.matcher(sentBody).find(),
            'No PAN shaped digit run may ever appear in a request body, body was ' + sentBody
        );
        System.assert(!sentBody.containsIgnoreCase('cvv'), 'A CVV must never be transmitted');
        System.assert(!sentBody.containsIgnoreCase('cvc'), 'A CVC must never be transmitted');
        System.assert(!sentBody.containsIgnoreCase('cardnumber'), 'A card number must never be transmitted');
        System.assert(!sentBody.containsIgnoreCase('card_number'), 'A card number must never be transmitted');
        System.assert(!sentBody.containsIgnoreCase('secret'), 'A gateway secret must never be transmitted');
        System.assert(!sentBody.containsIgnoreCase('apikey'), 'An API key must never be transmitted');
        System.assert(!sentBody.containsIgnoreCase('api_key'), 'An API key must never be transmitted');
    }

    @isTest
    static void authorizeDefaultsABlankCurrencyToUsd() {
        Merchant__c m = merchantWithActiveGateway();
        PayForceGatewayMock mock = installMock(200, '{"approved":true,"transactionToken":"' + TRANSACTION_TOKEN + '"}');

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceGatewayService.authorize(
            m.Id,
            AMOUNT,
            null,
            PAYMENT_METHOD_TOKEN
        );
        Test.stopTest();

        System.assertEquals(true, result.success, 'A blank currency should not stop the authorisation');
        System.assert(
            mock.lastRequestBody().contains('"currency":"USD"'),
            'A blank currency code should fall back to USD, body was ' + mock.lastRequestBody()
        );
    }

    // ---------------------------------------------------------------- authorize, failure

    @isTest
    static void authorizeReturnsTheResponseBodyOnANonTwoXxStatus() {
        Merchant__c m = merchantWithActiveGateway();
        String failureBody = '{"error":"card_declined","message":"The issuing bank declined this authorisation."}';
        PayForceGatewayMock mock = installMock(402, failureBody);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceGatewayService.authorize(
            m.Id,
            AMOUNT,
            'USD',
            PAYMENT_METHOD_TOKEN
        );
        Test.stopTest();

        System.assertEquals(false, result.success, 'A 402 should return success false');
        System.assertEquals('402', result.responseCode, 'The HTTP status should be reported as the response code');
        System.assertEquals(failureBody, result.errorMessage, 'The response body should be returned in errorMessage');
        System.assertEquals(null, result.transactionToken, 'A failed authorisation should carry no transaction token');
        System.assertEquals(1, mock.callCount, 'The failure path should still be a single callout');
    }

    @isTest
    static void authorizeThrowsTheGatewayExceptionAndSkipsTheCalloutWhenNothingIsActive() {
        Merchant__c m = merchantWithNoActiveGateway();
        PayForceGatewayMock mock = installMock(200, '{"approved":true}');
        Boolean thrown = false;
        String message = null;

        Test.startTest();
        try {
            PayForceGatewayService.authorize(m.Id, AMOUNT, 'USD', PAYMENT_METHOD_TOKEN);
        } catch (PayForceGatewayService.GatewayException e) {
            thrown = true;
            message = e.getMessage();
        }
        Test.stopTest();

        System.assertEquals(true, thrown, 'authorize should raise a GatewayException with no active connection');
        System.assertEquals(NO_ACTIVE_GATEWAY_MESSAGE, message, 'The contract message must be used verbatim');
        System.assertEquals(0, mock.callCount, 'No callout should be attempted without an active gateway connection');
    }

    // ---------------------------------------------------------------- capture

    @isTest
    static void captureSettlesAHeldTransaction() {
        Merchant__c m = merchantWithActiveGateway();
        PayForceGatewayMock mock = installMock(
            200,
            '{"captured":true,"transaction_id":"' + TRANSACTION_TOKEN + '","status":"succeeded"}'
        );

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceGatewayService.capture(m.Id, TRANSACTION_TOKEN, AMOUNT);
        Test.stopTest();

        System.assertEquals(true, result.success, 'A 200 capture acknowledgement should return success true');
        System.assertEquals(TRANSACTION_TOKEN, result.transactionToken, 'The settled transaction token should be returned');
        System.assertEquals('succeeded', result.responseCode, 'The declared status should be returned as the response code');
        System.assertEquals(null, result.errorMessage, 'A successful capture should carry no error message');
        System.assertEquals(
            CAPTURE_ENDPOINT,
            mock.lastRequest.getEndpoint(),
            'The endpoint must be callout: plus the Named Credential plus the capture path'
        );
        System.assertEquals(
            null,
            mock.lastRequest.getHeader('Authorization'),
            'Apex must never set an Authorization header on a capture either'
        );

        String sentBody = mock.lastRequestBody();
        System.assert(sentBody.contains(TRANSACTION_TOKEN), 'The capture should reference the held transaction token');
        System.assert(
            !sentBody.contains(PAYMENT_METHOD_TOKEN),
            'A capture should not replay the payment method token, the held transaction identifies the funds'
        );
        System.assert(
            !PAN_SHAPED_DIGIT_RUN.matcher(sentBody).find(),
            'No PAN shaped digit run may ever appear in a capture body, body was ' + sentBody
        );
    }

    @isTest
    static void captureReturnsTheResponseBodyOnANonTwoXxStatus() {
        Merchant__c m = merchantWithActiveGateway();
        String failureBody = '{"error":"capture_window_expired"}';
        PayForceGatewayMock mock = installMock(500, failureBody);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceGatewayService.capture(m.Id, TRANSACTION_TOKEN, AMOUNT);
        Test.stopTest();

        System.assertEquals(false, result.success, 'A 500 should return success false');
        System.assertEquals('500', result.responseCode, 'The HTTP status should be reported as the response code');
        System.assertEquals(failureBody, result.errorMessage, 'The response body should be returned in errorMessage');
        System.assertEquals(1, mock.callCount, 'The capture failure path should still be a single callout');
    }

    @isTest
    static void captureThrowsTheGatewayExceptionAndSkipsTheCalloutWhenNothingIsActive() {
        Merchant__c m = merchantWithNoActiveGateway();
        PayForceGatewayMock mock = installMock(200, '{"captured":true}');
        Boolean thrown = false;
        String message = null;

        Test.startTest();
        try {
            PayForceGatewayService.capture(m.Id, TRANSACTION_TOKEN, AMOUNT);
        } catch (PayForceGatewayService.GatewayException e) {
            thrown = true;
            message = e.getMessage();
        }
        Test.stopTest();

        System.assertEquals(true, thrown, 'capture should raise a GatewayException with no active connection');
        System.assertEquals(NO_ACTIVE_GATEWAY_MESSAGE, message, 'The contract message must be used verbatim');
        System.assertEquals(0, mock.callCount, 'No callout should be attempted without an active gateway connection');
    }

    // ---------------------------------------------------------------- a 200 is not always an approval

    @isTest
    static void aTwoHundredCarryingADeclineStatusIsNotASuccess() {
        Merchant__c m = merchantWithActiveGateway();
        installMock(200, '{"status":"declined","message":"Insufficient funds."}');

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceGatewayService.authorize(
            m.Id,
            AMOUNT,
            'USD',
            PAYMENT_METHOD_TOKEN
        );
        Test.stopTest();

        System.assertEquals(false, result.success, 'A declined status inside a 200 must not read as an authorisation');
        System.assertEquals('declined', result.responseCode, 'The declared status should be reported as the response code');
        System.assertEquals('Insufficient funds.', result.errorMessage, 'The decline reason should be surfaced');
        System.assertEquals(null, result.transactionToken, 'A decline should carry no transaction token');
    }

    @isTest
    static void aTwoHundredCarryingApprovedFalseReadsTheNestedErrorMessage() {
        Merchant__c m = merchantWithActiveGateway();
        installMock(200, '{"approved":false,"error":{"message":"Do not honour."}}');

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceGatewayService.authorize(
            m.Id,
            AMOUNT,
            'USD',
            PAYMENT_METHOD_TOKEN
        );
        Test.stopTest();

        System.assertEquals(false, result.success, 'approved false must not read as an authorisation');
        System.assertEquals('200', result.responseCode, 'With no declared code the HTTP status should be reported');
        System.assertEquals('Do not honour.', result.errorMessage, 'A nested error object should still yield its message');
    }

    @isTest
    static void aTwoHundredWithAListValuedMessageFallsThroughToTheNextKey() {
        Merchant__c m = merchantWithActiveGateway();
        installMock(200, '{"approved":false,"message":["queued"],"detail":"Batch rejected by the risk engine."}');

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceGatewayService.authorize(
            m.Id,
            AMOUNT,
            'USD',
            PAYMENT_METHOD_TOKEN
        );
        Test.stopTest();

        System.assertEquals(false, result.success, 'approved false must not read as an authorisation');
        System.assertEquals(
            'Batch rejected by the risk engine.',
            result.errorMessage,
            'A list valued candidate should be skipped in favour of the next readable key'
        );
    }

    @isTest
    static void aStringBooleanFlagAndAnIdKeyAreBothUnderstood() {
        Merchant__c m = merchantWithActiveGateway();
        installMock(200, '{"success":"true","id":"' + TRANSACTION_TOKEN + '","warnings":[]}');

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceGatewayService.authorize(
            m.Id,
            AMOUNT,
            'USD',
            PAYMENT_METHOD_TOKEN
        );
        Test.stopTest();

        System.assertEquals(true, result.success, 'A string boolean flag should be understood as a boolean');
        System.assertEquals(TRANSACTION_TOKEN, result.transactionToken, 'An id key should be accepted as the transaction token');
        System.assertEquals('200', result.responseCode, 'With no declared code the HTTP status should be reported');
    }

    @isTest
    static void aTwoHundredWithNoBodyIsAnAcknowledgement() {
        Merchant__c m = merchantWithActiveGateway();
        installMock(204, '');

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceGatewayService.capture(m.Id, TRANSACTION_TOKEN, AMOUNT);
        Test.stopTest();

        System.assertEquals(true, result.success, 'A 204 acknowledgement should be treated as a success');
        System.assertEquals('204', result.responseCode, 'The HTTP status should be reported as the response code');
        System.assertEquals(null, result.transactionToken, 'An empty acknowledgement carries no token');
        System.assertEquals(null, result.errorMessage, 'An empty acknowledgement carries no error');
    }

    @isTest
    static void aTwoHundredWithAnUnreadableBodyIsNotTrusted() {
        Merchant__c m = merchantWithActiveGateway();
        String unreadableBody = '<html><body>Gateway under maintenance</body></html>';
        installMock(200, unreadableBody);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceGatewayService.authorize(
            m.Id,
            AMOUNT,
            'USD',
            PAYMENT_METHOD_TOKEN
        );
        Test.stopTest();

        System.assertEquals(false, result.success, 'A 2xx that is not JSON must not be trusted as an authorisation');
        System.assertEquals('200', result.responseCode, 'The HTTP status should still be reported');
        System.assertEquals(unreadableBody, result.errorMessage, 'The unreadable body should be surfaced for diagnosis');
        System.assertEquals(null, result.transactionToken, 'An unreadable response carries no token');
    }

    // ---------------------------------------------------------------- scrubbing and trimming

    @isTest
    static void panShapedTextComingBackFromTheGatewayIsScrubbed() {
        Merchant__c m = merchantWithActiveGateway();
        installMock(402, '{"message":"Instrument ' + DIGIT_RUN_TO_SCRUB + ' was rejected."}');

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceGatewayService.authorize(
            m.Id,
            AMOUNT,
            'USD',
            PAYMENT_METHOD_TOKEN
        );
        Test.stopTest();

        System.assertEquals(false, result.success, 'A 402 should return success false');
        System.assert(
            !result.errorMessage.contains(DIGIT_RUN_TO_SCRUB),
            'A PAN shaped digit run must never survive into an AuthResult, was ' + result.errorMessage
        );
        System.assert(
            result.errorMessage.contains('[redacted]'),
            'The scrubbed run should be replaced with a redaction marker, was ' + result.errorMessage
        );
        System.assert(
            result.errorMessage.contains('was rejected.'),
            'The rest of the gateway message should survive scrubbing, was ' + result.errorMessage
        );
    }

    @isTest
    static void oversizeGatewayTextIsTrimmedToTheDeployedFieldLengths() {
        Merchant__c m = merchantWithActiveGateway();

        // Gateway_Error_Message__c holds 32768 characters.
        installMock(503, 'X'.repeat(40000));

        Test.startTest();
        PayForceGatewayService.AuthResult failure = PayForceGatewayService.authorize(
            m.Id,
            AMOUNT,
            'USD',
            PAYMENT_METHOD_TOKEN
        );

        // Gateway_Response_Code__c holds 50 characters.
        installMock(200, '{"status":"' + 'c'.repeat(80) + '","approved":true}');
        PayForceGatewayService.AuthResult oversizeCode = PayForceGatewayService.authorize(
            m.Id,
            AMOUNT,
            'USD',
            PAYMENT_METHOD_TOKEN
        );
        Test.stopTest();

        System.assertEquals(false, failure.success, 'A 503 should return success false');
        System.assertEquals(
            32768,
            failure.errorMessage.length(),
            'errorMessage should be trimmed to the deployed Gateway_Error_Message__c length'
        );
        System.assertEquals(true, oversizeCode.success, 'An unrecognised status string should not read as a decline');
        System.assertEquals(
            50,
            oversizeCode.responseCode.length(),
            'responseCode should be trimmed to the deployed Gateway_Response_Code__c length'
        );
    }

    // ---------------------------------------------------------------- argument guards

    @isTest
    static void authorizeRejectsABlankPaymentMethodTokenWithoutCallingOut() {
        Merchant__c m = merchantWithActiveGateway();
        PayForceGatewayMock mock = installMock(200, '{"approved":true}');
        Boolean thrown = false;
        String message = null;

        Test.startTest();
        try {
            PayForceGatewayService.authorize(m.Id, AMOUNT, 'USD', '   ');
        } catch (PayForceGatewayService.GatewayException e) {
            thrown = true;
            message = e.getMessage();
        }
        Test.stopTest();

        System.assertEquals(true, thrown, 'A blank payment method token should raise a GatewayException');
        System.assertEquals(PAYMENT_METHOD_TOKEN_REQUIRED_MESSAGE, message, 'The guard message should explain the token is required');
        System.assertEquals(0, mock.callCount, 'No callout should be attempted without an instrument token');
    }

    @isTest
    static void captureRejectsABlankTransactionTokenWithoutCallingOut() {
        Merchant__c m = merchantWithActiveGateway();
        PayForceGatewayMock mock = installMock(200, '{"captured":true}');
        Boolean thrown = false;
        String message = null;

        Test.startTest();
        try {
            PayForceGatewayService.capture(m.Id, null, AMOUNT);
        } catch (PayForceGatewayService.GatewayException e) {
            thrown = true;
            message = e.getMessage();
        }
        Test.stopTest();

        System.assertEquals(true, thrown, 'A blank transaction token should raise a GatewayException');
        System.assertEquals(TRANSACTION_TOKEN_REQUIRED_MESSAGE, message, 'The guard message should explain the token is required');
        System.assertEquals(0, mock.callCount, 'No callout should be attempted without a held transaction');
    }

    @isTest
    static void aNonPositiveAmountIsRejectedOnBothOperations() {
        Merchant__c m = merchantWithActiveGateway();
        PayForceGatewayMock mock = installMock(200, '{"approved":true}');
        Integer rejections = 0;
        String lastMessage = null;

        Test.startTest();
        try {
            PayForceGatewayService.authorize(m.Id, 0, 'USD', PAYMENT_METHOD_TOKEN);
        } catch (PayForceGatewayService.GatewayException e) {
            rejections++;
            lastMessage = e.getMessage();
        }
        try {
            PayForceGatewayService.authorize(m.Id, null, 'USD', PAYMENT_METHOD_TOKEN);
        } catch (PayForceGatewayService.GatewayException e) {
            rejections++;
            lastMessage = e.getMessage();
        }
        try {
            PayForceGatewayService.capture(m.Id, TRANSACTION_TOKEN, -5.00);
        } catch (PayForceGatewayService.GatewayException e) {
            rejections++;
            lastMessage = e.getMessage();
        }
        Test.stopTest();

        System.assertEquals(3, rejections, 'Zero, null and negative amounts should each raise a GatewayException');
        System.assertEquals(AMOUNT_REQUIRED_MESSAGE, lastMessage, 'The guard message should explain the amount requirement');
        System.assertEquals(0, mock.callCount, 'No callout should be attempted for an illegal amount');
    }

    @isTest
    static void aConnectionWithoutANamedCredentialCannotCallOut() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c live = PayForceTestDataFactory.gateway(m, true);
        live.Named_Credential_API_Name__c = null;
        update live;

        PayForceGatewayMock mock = installMock(200, '{"approved":true}');
        Boolean thrown = false;
        String message = null;

        Test.startTest();
        try {
            PayForceGatewayService.authorize(m.Id, AMOUNT, 'USD', PAYMENT_METHOD_TOKEN);
        } catch (PayForceGatewayService.GatewayException e) {
            thrown = true;
            message = e.getMessage();
        }
        Test.stopTest();

        System.assertEquals(true, thrown, 'A connection with no Named Credential should raise a GatewayException');
        System.assertEquals(NO_NAMED_CREDENTIAL_MESSAGE, message, 'The guard should name the missing Named Credential');
        System.assertEquals(
            0,
            mock.callCount,
            'No callout may be attempted without a Named Credential - an endpoint is never built from a literal host'
        );
    }

    @isTest
    static void aLiteralUrlInTheNamedCredentialFieldIsRefused() {
        // Named_Credential_API_Name__c is admin-editable Text(255) and is concatenated straight into
        // the endpoint. A value shaped like a URL with a query string is exactly how an inline
        // credential would arrive, and it must never be sent.
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c live = PayForceTestDataFactory.gateway(m, true);
        live.Named_Credential_API_Name__c = 'https://api.example.invalid/pay?inline_credential=REDACTED';
        update live;

        PayForceGatewayMock mock = installMock(200, '{"approved":true}');
        Boolean thrown = false;
        String message = null;

        Test.startTest();
        try {
            PayForceGatewayService.authorize(m.Id, AMOUNT, 'USD', PAYMENT_METHOD_TOKEN);
        } catch (PayForceGatewayService.GatewayException e) {
            thrown = true;
            message = e.getMessage();
        }
        Test.stopTest();

        System.assertEquals(true, thrown, 'A URL in the Named Credential field should raise a GatewayException');
        System.assertEquals(BAD_NAMED_CREDENTIAL_MESSAGE, message, 'The guard should say a Named Credential name is required');
        System.assertEquals(0, mock.callCount, 'Nothing may be sent to an endpoint assembled from a literal host');
    }

    // ================================================================ bank debit (eCheck)

    private static final String AUTHNET_APPROVED_BODY =
        '{"transactionResponse":{"responseCode":"1","transId":"80060000123",' +
        '"messages":[{"code":"1","description":"This transaction has been approved."}]},' +
        '"messages":{"resultCode":"Ok","message":[{"code":"I00001","text":"Successful."}]}}';
    private static final String AUTHNET_DECLINED_BODY =
        '{"transactionResponse":{"responseCode":"2","transId":"0",' +
        '"errors":[{"errorCode":"2","errorText":"This transaction has been declined."}]},' +
        '"messages":{"resultCode":"Error","message":[{"code":"E00027","text":"The transaction was unsuccessful."}]}}';

    private static Merchant__c merchantOnAuthorizeNet() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Gateway_Connection__c g = PayForceTestDataFactory.gateway(m, true, 'Authorize.Net');
        g.Authorize_Net_Api_Login_Id__c = 'testLoginId';
        g.Authorize_Net_Transaction_Key__c = 'testTransactionKey';
        update g;
        return m;
    }

    @isTest
    static void authorizeBankSendsOneAuthCaptureCarryingTheOpaqueTokenAndNothingElse() {
        Merchant__c m = merchantOnAuthorizeNet();
        PayForceGatewayMock mock = new PayForceGatewayMock(200, AUTHNET_APPROVED_BODY);
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceGatewayService.authorizeBank(m.Id, AMOUNT, 'USD', PAYMENT_METHOD_TOKEN, 'Test Bank');
        Test.stopTest();

        Assert.isTrue(result.success, 'An approved eCheck is a success.');
        Assert.areEqual('80060000123', result.transactionToken, 'The gateway transaction id is returned.');
        Assert.areEqual(1, mock.callCount, 'A bank debit is exactly one callout: there is no capture step.');

        String body = mock.lastRequest.getBody();
        Assert.isTrue(body.contains('"transactionType":"authCaptureTransaction"'), 'An eCheck is a one-step debit.');
        Assert.isFalse(body.contains('authOnlyTransaction'), 'An eCheck cannot be authorised and held.');
        Assert.isFalse(body.contains('priorAuthCaptureTransaction'), 'An eCheck has no prior-auth capture.');
        Assert.isTrue(body.contains('"dataValue":"' + PAYMENT_METHOD_TOKEN + '"'), 'The instrument is the opaque token.');
        Assert.isTrue(body.contains('"description":"ACH payment - Test Bank"'), 'The bank name reaches the order description.');
        Assert.isFalse(body.contains('bankAccount'), 'No raw bank account is ever placed in the request.');
        Assert.isFalse(PAN_SHAPED_DIGIT_RUN.matcher(body).find(), 'No digit run shaped like an account or card number.');
        Assert.isTrue(mock.lastRequest.getEndpoint().startsWith('callout:'), 'The callout goes through the Named Credential.');
    }

    @isTest
    static void authorizeBankWithNoBankNameStillDescribesTheOrder() {
        Merchant__c m = merchantOnAuthorizeNet();
        PayForceGatewayMock mock = new PayForceGatewayMock(200, AUTHNET_APPROVED_BODY);
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.authorizeBank(m.Id, AMOUNT, 'USD', PAYMENT_METHOD_TOKEN, '  ');
        Test.stopTest();

        Assert.isTrue(mock.lastRequest.getBody().contains('"description":"ACH payment"'), 'A blank bank name is left out.');
    }

    @isTest
    static void authorizeBankReportsADeclineAsNotSuccessful() {
        Merchant__c m = merchantOnAuthorizeNet();
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, AUTHNET_DECLINED_BODY));

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceGatewayService.authorizeBank(m.Id, AMOUNT, 'USD', PAYMENT_METHOD_TOKEN, null);
        Test.stopTest();

        Assert.isFalse(result.success, 'A declined debit is not a success.');
        Assert.areEqual('2', result.responseCode, 'The gateway response code is kept.');
        Assert.isTrue(String.isNotBlank(result.errorMessage), 'The decline reason is kept.');
    }

    @isTest
    static void authorizeBankRefusesAMerchantThatIsNotOnAuthorizeNetWithoutCallingOut() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(m, true, 'Stripe');
        PayForceGatewayMock mock = new PayForceGatewayMock(200, AUTHNET_APPROVED_BODY);
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        String message = null;
        try {
            PayForceGatewayService.authorizeBank(m.Id, AMOUNT, 'USD', PAYMENT_METHOD_TOKEN, null);
        } catch (PayForceGatewayService.GatewayException e) {
            message = e.getMessage();
        }
        Test.stopTest();

        Assert.isNotNull(message, 'A gateway that cannot debit a bank account must say so.');
        Assert.isTrue(message.contains('only wired for Authorize.Net'), 'The message names the limitation.');
        Assert.areEqual(0, mock.callCount, 'Nothing is sent to the wrong gateway.');
    }

    @isTest
    static void authorizeBankRejectsABlankTokenAndANonPositiveAmountWithoutCallingOut() {
        Merchant__c m = merchantOnAuthorizeNet();
        PayForceGatewayMock mock = new PayForceGatewayMock(200, AUTHNET_APPROVED_BODY);
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        String blankToken = null;
        String zeroAmount = null;
        try {
            PayForceGatewayService.authorizeBank(m.Id, AMOUNT, 'USD', ' ', null);
        } catch (PayForceGatewayService.GatewayException e) {
            blankToken = e.getMessage();
        }
        try {
            PayForceGatewayService.authorizeBank(m.Id, 0, 'USD', PAYMENT_METHOD_TOKEN, null);
        } catch (PayForceGatewayService.GatewayException e) {
            zeroAmount = e.getMessage();
        }
        Test.stopTest();

        Assert.areEqual(PAYMENT_METHOD_TOKEN_REQUIRED_MESSAGE, blankToken, 'A token is required.');
        Assert.areEqual(AMOUNT_REQUIRED_MESSAGE, zeroAmount, 'A positive amount is required.');
        Assert.areEqual(0, mock.callCount, 'No callout for a request that cannot be legal.');
    }
}

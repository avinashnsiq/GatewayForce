/**
 * Tests for PayForceStripeAdapter.
 *
 * The point of this class is that we speak Stripe's dialect exactly, so most of these assert on the
 * request we put on the wire, not just on what we do with the reply. Getting the amount unit or the
 * capture path subtly wrong is the kind of bug that only shows up as a real customer being charged
 * a hundred times too much.
 */
@IsTest
private class PayForceStripeAdapterTest {

    private static final String NC = 'GatewayForce_Stripe_Sandbox';
    private static final String PM_TOKEN = 'pm_card_visa';
    private static final String INTENT = 'pi_3Abc123XyZ';

    private static String intentJson(String status) {
        return '{"id":"' + INTENT + '","object":"payment_intent","status":"' + status + '","amount":1234}';
    }

    private static String errorJson(String code, String declineCode, String message) {
        return '{"error":{"type":"card_error","code":"' + code + '","decline_code":"' + declineCode +
            '","message":"' + message + '"}}';
    }

    private static Map<String, String> formOf(HttpRequest request) {
        Map<String, String> out = new Map<String, String>();
        for (String pair : request.getBody().split('&')) {
            List<String> kv = pair.split('=');
            out.put(
                EncodingUtil.urlDecode(kv[0], 'UTF-8'),
                kv.size() > 1 ? EncodingUtil.urlDecode(kv[1], 'UTF-8') : ''
            );
        }
        return out;
    }

    // ------------------------------------------------------------------ amount conversion

    @IsTest
    static void amountsTravelInTheCurrencysMinorUnit() {
        Test.startTest();
        Assert.areEqual(1234L, PayForceStripeAdapter.minorUnits(12.34, 'USD'), '12.34 USD is 1234 cents.');
        Assert.areEqual(100L, PayForceStripeAdapter.minorUnits(1, 'usd'), 'The currency code is case insensitive.');
        Assert.areEqual(1234L, PayForceStripeAdapter.minorUnits(1234, 'JPY'), 'Yen has no minor unit, so it travels whole.');
        Assert.areEqual(5000L, PayForceStripeAdapter.minorUnits(5000, 'KRW'), 'Won has no minor unit either.');
        Assert.areEqual(100L, PayForceStripeAdapter.minorUnits(1, null), 'A missing currency falls back to USD.');
        Test.stopTest();
    }

    @IsTest
    static void fractionalCentsRoundUpRatherThanVanish() {
        Test.startTest();
        // Truncating here would quietly shave money off every such charge.
        Assert.areEqual(1235L, PayForceStripeAdapter.minorUnits(12.345, 'USD'), '12.345 rounds half up to 1235.');
        Assert.areEqual(1L, PayForceStripeAdapter.minorUnits(0.005, 'USD'), 'Half a cent rounds to one.');
        Test.stopTest();
    }

    // ------------------------------------------------------------------ authorize

    @IsTest
    static void authorizeCreatesAManualCapturePaymentIntent() {
        PayForceGatewayMock mock = new PayForceGatewayMock(200, intentJson('requires_capture'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceStripeAdapter.authorize(NC, 12.34, 'USD', PM_TOKEN);
        Test.stopTest();

        Assert.isTrue(result.success, 'requires_capture is a successful authorization.');
        Assert.areEqual(INTENT, result.transactionToken, 'The PaymentIntent id is the transaction token.');
        Assert.areEqual('requires_capture', result.responseCode, 'The Stripe status is the response code.');

        HttpRequest sent = mock.lastRequest;
        Assert.isTrue(
            sent.getEndpoint().endsWith('/v1/payment_intents'),
            'Expected the PaymentIntents endpoint, got ' + sent.getEndpoint()
        );
        Assert.isTrue(sent.getEndpoint().startsWith('callout:'), 'The key must come from the Named Credential.');
        Assert.areEqual('POST', sent.getMethod(), 'Stripe creates intents with POST.');
        Assert.isTrue(
            sent.getHeader('Content-Type').startsWith('application/x-www-form-urlencoded'),
            'Stripe takes form encoding, not JSON.'
        );

        Map<String, String> form = formOf(sent);
        Assert.areEqual('1234', form.get('amount'), 'The amount must be in cents.');
        Assert.areEqual('usd', form.get('currency'), 'Stripe wants a lowercase currency.');
        Assert.areEqual(PM_TOKEN, form.get('payment_method'), 'The opaque token identifies the instrument.');
        Assert.areEqual('manual', form.get('capture_method'), 'An authorization must not take the money; PayForceAutoCapture does that next.');
        Assert.areEqual('true', form.get('confirm'), 'The intent has to be confirmed to hold funds.');
        Assert.areEqual(
            'never', form.get('automatic_payment_methods[allow_redirects]'),
            'There is no browser to redirect, so redirects must be off.'
        );
    }

    @IsTest
    static void authorizeSendsAnIdempotencyKeyAndNoAuthorizationHeader() {
        PayForceGatewayMock mock = new PayForceGatewayMock(200, intentJson('requires_capture'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeAdapter.authorize(NC, 10, 'USD', PM_TOKEN);
        Test.stopTest();

        Assert.isNotNull(mock.lastRequest.getHeader('Idempotency-Key'), 'A retry must not charge twice.');
        Assert.isNull(
            mock.lastRequest.getHeader('Authorization'),
            'Apex must never set the key itself; the Named Credential owns that header.'
        );
    }

    @IsTest
    static void theSameChargeProducesTheSameIdempotencyKey() {
        PayForceGatewayMock mock = new PayForceGatewayMock(200, intentJson('requires_capture'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeAdapter.authorize(NC, 10, 'USD', PM_TOKEN);
        String first = mock.lastRequest.getHeader('Idempotency-Key');
        PayForceStripeAdapter.authorize(NC, 10, 'USD', PM_TOKEN);
        String second = mock.lastRequest.getHeader('Idempotency-Key');
        PayForceStripeAdapter.authorize(NC, 11, 'USD', PM_TOKEN);
        String different = mock.lastRequest.getHeader('Idempotency-Key');
        Test.stopTest();

        Assert.areEqual(first, second, 'Retrying the same charge must reuse the key.');
        Assert.areNotEqual(first, different, 'A different amount is a different charge.');
    }

    @IsTest
    static void aDeclineIsAFailureAndNotAnException() {
        Test.setMock(
            HttpCalloutMock.class,
            new PayForceGatewayMock(402, errorJson('card_declined', 'insufficient_funds', 'Your card has insufficient funds.'))
        );

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceStripeAdapter.authorize(NC, 12.34, 'USD', PM_TOKEN);
        Test.stopTest();

        Assert.isFalse(result.success, 'A declined card is a failed authorization.');
        Assert.areEqual(
            'insufficient_funds', result.responseCode,
            'The decline code is the most specific answer Stripe gives, so it wins over the generic code.'
        );
        Assert.areEqual('Your card has insufficient funds.', result.errorMessage, 'The payer-facing reason is kept.');
    }

    @IsTest
    static void aTwoHundredCanStillBeADecline() {
        // Stripe answers 200 with status requires_payment_method when the intent survives but the
        // card did not. Trusting the HTTP code alone would book this as a successful payment.
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, intentJson('requires_payment_method')));

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceStripeAdapter.authorize(NC, 12.34, 'USD', PM_TOKEN);
        Test.stopTest();

        Assert.isFalse(result.success, 'requires_payment_method means nothing was authorized.');
        Assert.areEqual('requires_payment_method', result.responseCode, 'The state is reported as given.');
        Assert.isTrue(result.errorMessage.contains('requires_payment_method'), 'The state belongs in the message too.');
    }

    // ------------------------------------------------------------------ capture

    @IsTest
    static void captureHitsTheIntentsOwnCapturePath() {
        PayForceGatewayMock mock = new PayForceGatewayMock(200, intentJson('succeeded'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceStripeAdapter.capture(NC, INTENT, 12.34, 'USD');
        Test.stopTest();

        Assert.isTrue(result.success, 'succeeded is a captured payment.');
        Assert.isTrue(
            mock.lastRequest.getEndpoint().endsWith('/v1/payment_intents/' + INTENT + '/capture'),
            'Expected the capture sub-resource, got ' + mock.lastRequest.getEndpoint()
        );
        Assert.areEqual('1234', formOf(mock.lastRequest).get('amount_to_capture'), 'Partial capture travels in cents.');
    }

    // ------------------------------------------------------------------ refund

    @IsTest
    static void aSecondRefundOfTheSameAmountIsADifferentRequestToStripe() {
        // Stripe replays the first answer for a repeated Idempotency-Key, so a second $5 refund on the same
        // intent used to be silently dropped. What was already refunded now goes into the key.
        PayForceGatewayMock mock = new PayForceGatewayMock(200, '{"id":"re_1Abc","object":"refund","status":"succeeded"}');
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeAdapter.refund(NC, INTENT, 5.00, 'USD', '0.00');
        String first = mock.lastRequest.getHeader('Idempotency-Key');
        PayForceStripeAdapter.refund(NC, INTENT, 5.00, 'USD', '5.00');
        String second = mock.lastRequest.getHeader('Idempotency-Key');
        PayForceStripeAdapter.refund(NC, INTENT, 5.00, 'USD', '5.00');
        String again = mock.lastRequest.getHeader('Idempotency-Key');
        Test.stopTest();

        Assert.areNotEqual(first, second, 'The same amount after something was refunded must be a new request.');
        Assert.areEqual(second, again, 'A retry in the same state must keep its key, so it replays instead of refunding twice.');
    }

    @IsTest
    static void refundPostsAgainstThePaymentIntent() {
        PayForceGatewayMock mock = new PayForceGatewayMock(200, '{"id":"re_1Abc","object":"refund","status":"succeeded"}');
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceStripeAdapter.refund(NC, INTENT, 5.00, 'USD');
        Test.stopTest();

        Assert.isTrue(result.success, 'A succeeded refund is a success.');
        Assert.areEqual('re_1Abc', result.transactionToken, 'The refund id comes back as the token.');
        Assert.isTrue(mock.lastRequest.getEndpoint().endsWith('/v1/refunds'), 'Refunds have their own endpoint.');

        Map<String, String> form = formOf(mock.lastRequest);
        Assert.areEqual(INTENT, form.get('payment_intent'), 'The refund is tied to the intent.');
        Assert.areEqual('500', form.get('amount'), 'Five dollars is 500 cents.');
    }

    // ------------------------------------------------------------------ ping

    @IsTest
    static void pingAsksStripeForTheBalanceAndNeedsNoStatus() {
        PayForceGatewayMock mock = new PayForceGatewayMock(200, '{"object":"balance","available":[]}');
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceStripeAdapter.ping(NC);
        Test.stopTest();

        Assert.isTrue(result.success, 'A 200 from /v1/balance means the key works.');
        Assert.areEqual('GET', mock.lastRequest.getMethod(), 'Reading the balance is a GET.');
        Assert.isTrue(mock.lastRequest.getEndpoint().endsWith('/v1/balance'), 'Expected the balance endpoint.');
        // An unset body reads back as empty rather than null, so the header is the real proof
        // that nothing was sent: the adapter only sets Content-Type when it has a body.
        Assert.isTrue(String.isBlank(mock.lastRequest.getBody()), 'A GET carries no body.');
        Assert.isNull(mock.lastRequest.getHeader('Content-Type'), 'No body means no Content-Type.');
    }

    @IsTest
    static void pingFailsLoudlyOnABadKey() {
        Test.setMock(
            HttpCalloutMock.class,
            new PayForceGatewayMock(401, '{"error":{"type":"invalid_request_error","message":"Invalid API Key provided."}}')
        );

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceStripeAdapter.ping(NC);
        Test.stopTest();

        Assert.isFalse(result.success, 'A rejected key is not a working connection.');
        Assert.areEqual('invalid_request_error', result.responseCode, 'The error type identifies the problem.');
    }

    // ------------------------------------------------------------------ event lookup

    @IsTest
    static void fetchEventReturnsWhatStripeSays() {
        Test.setMock(
            HttpCalloutMock.class,
            new PayForceGatewayMock(200, '{"id":"evt_1","type":"payment_intent.succeeded","data":{"object":{"id":"' + INTENT + '"}}}')
        );

        Test.startTest();
        Map<String, Object> event = PayForceStripeAdapter.fetchEvent(NC, 'evt_1');
        Test.stopTest();

        Assert.isNotNull(event, 'A known event comes back.');
        Assert.areEqual('payment_intent.succeeded', event.get('type'), 'The event type is read from Stripe, not the caller.');
    }

    @IsTest
    static void fetchEventReturnsNullForAnEventStripeDoesNotKnow() {
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(404, '{"error":{"message":"No such event"}}'));

        Test.startTest();
        Map<String, Object> event = PayForceStripeAdapter.fetchEvent(NC, 'evt_forged');
        Test.stopTest();

        Assert.isNull(event, 'An id Stripe does not recognise must not be treated as a real event.');
    }

    @IsTest
    static void fetchEventSurvivesGarbage() {
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, 'this is not json'));

        Test.startTest();
        Map<String, Object> event = PayForceStripeAdapter.fetchEvent(NC, 'evt_1');
        Test.stopTest();

        Assert.isNull(event, 'An unparseable body is not an event.');
    }

    // ------------------------------------------------------------------ scrubbing

    @IsTest
    static void aCardShapedRunNeverSurvivesIntoAnErrorMessage() {
        Test.setMock(
            HttpCalloutMock.class,
            new PayForceGatewayMock(402, '{"error":{"code":"card_declined","message":"The card 4242424242424242 was declined."}}')
        );

        Test.startTest();
        PayForceGatewayService.AuthResult result = PayForceStripeAdapter.authorize(NC, 10, 'USD', PM_TOKEN);
        Test.stopTest();

        Assert.isFalse(
            result.errorMessage.contains('4242424242424242'),
            'A card-shaped digit run must be redacted before it can reach a field: ' + result.errorMessage
        );
        Assert.isTrue(result.errorMessage.contains('[redacted]'), 'The redaction should be visible, not silent.');
    }

    // ------------------------------------------------------------------ Auto Pay EMI

    private static final String CUSTOMER_ID = 'cus_test_4c1d90ab';
    private static final String PAYMENT_METHOD_ID = 'pm_test_2f9a64de';

    /** Routes by endpoint: createPaymentIntent's saveForFutureUse path makes two different calls. */
    private class CustomerAndIntentMock implements HttpCalloutMock {
        Integer customerCalls = 0;
        Integer intentCalls = 0;
        HttpRequest lastCustomerRequest;
        HttpRequest lastIntentRequest;

        public HttpResponse respond(HttpRequest request) {
            HttpResponse response = new HttpResponse();
            response.setHeader('Content-Type', 'application/json');
            response.setStatusCode(200);
            if (request.getEndpoint().contains('/v1/customers')) {
                customerCalls++;
                lastCustomerRequest = request;
                response.setBody('{"id":"' + CUSTOMER_ID + '","object":"customer"}');
            } else {
                intentCalls++;
                lastIntentRequest = request;
                response.setBody(
                    '{"id":"' + INTENT + '","object":"payment_intent","status":"requires_capture",' +
                        '"client_secret":"' + INTENT + '_secret_test","amount":1234}'
                );
            }
            return response;
        }
    }

    @IsTest
    static void createCustomerMintsAStripeCustomer() {
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, '{"id":"' + CUSTOMER_ID + '","object":"customer"}'));

        Test.startTest();
        PayForceStripeAdapter.CustomerResult result = PayForceStripeAdapter.createCustomer(NC, 'payer@example.com');
        Test.stopTest();

        Assert.isTrue(result.success, 'Stripe answered with a customer id.');
        Assert.areEqual(CUSTOMER_ID, result.customerId);
    }

    @IsTest
    static void createCustomerReportsAStripeError() {
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(400, '{"error":{"message":"Invalid email."}}'));

        Test.startTest();
        PayForceStripeAdapter.CustomerResult result = PayForceStripeAdapter.createCustomer(NC, 'not-an-email');
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual('Invalid email.', result.errorMessage);
    }

    @IsTest
    static void savingForFutureUseMintsACustomerAndAsksStripeToKeepTheCard() {
        CustomerAndIntentMock mock = new CustomerAndIntentMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeAdapter.IntentResult result = PayForceStripeAdapter.createPaymentIntent(
            NC, 10, 'USD', 'EMI instalment', 'link_token_x', 'pk_test', 'scope', true, null, 'payer@example.com'
        );
        Test.stopTest();

        Assert.areEqual(1, mock.customerCalls, 'No existing customer was given, so one is minted.');
        Assert.areEqual(1, mock.intentCalls);
        Assert.areEqual(CUSTOMER_ID, result.customerId, 'The new customer id is handed back to the caller to store.');
        Map<String, String> form = formOf(mock.lastIntentRequest);
        Assert.areEqual(CUSTOMER_ID, form.get('customer'));
        Assert.areEqual('off_session', form.get('setup_future_usage'));
    }

    @IsTest
    static void savingForFutureUseReusesAnExistingCustomer() {
        CustomerAndIntentMock mock = new CustomerAndIntentMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeAdapter.createPaymentIntent(
            NC, 10, 'USD', 'EMI instalment', 'link_token_x', 'pk_test', 'scope', true, CUSTOMER_ID, null
        );
        Test.stopTest();

        Assert.areEqual(0, mock.customerCalls, 'A customer id was already given - nothing to mint.');
        Assert.areEqual(CUSTOMER_ID, formOf(mock.lastIntentRequest).get('customer'));
    }

    @IsTest
    static void anOrdinaryIntentAsksForNothingStripeWouldRemember() {
        PayForceGatewayMock mock = new PayForceGatewayMock(
            200, '{"id":"' + INTENT + '","client_secret":"x_secret","status":"requires_capture"}'
        );
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeAdapter.createPaymentIntent(NC, 10, 'USD', 'Payment', 'link_token_x', 'pk_test', 'scope');
        Test.stopTest();

        Map<String, String> form = formOf(mock.lastRequest);
        Assert.isFalse(form.containsKey('customer'), 'Every caller before Auto Pay EMI existed must see no customer param.');
        Assert.isFalse(form.containsKey('setup_future_usage'));
    }

    @IsTest
    static void bankIntentAsksStripeForUsBankAccountOnlyRatherThanAutomaticMethods() {
        PayForceGatewayMock mock = new PayForceGatewayMock(
            200, '{"id":"' + INTENT + '","client_secret":"x_secret","status":"requires_capture"}'
        );
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeAdapter.IntentResult result = PayForceStripeAdapter.createBankPaymentIntent(
            NC, 10, 'USD', 'Payment', 'link_token_x', 'pk_test', 'scope'
        );
        Test.stopTest();

        Assert.isTrue(result.success);
        Map<String, String> form = formOf(mock.lastRequest);
        Assert.areEqual('us_bank_account', form.get('payment_method_types[0]'));
        Assert.areEqual(
            'microdeposits', form.get('payment_method_options[us_bank_account][verification_method]'),
            'Financial Connections crashes under Lightning Web Security - manual entry only.'
        );
        Assert.isFalse(
            form.containsKey('capture_method'),
            'Stripe refuses capture_method=manual outright for us_bank_account - this method must take Stripe\'s automatic default.'
        );
        Assert.isFalse(
            form.containsKey('automatic_payment_methods[enabled]'),
            'payment_method_types and automatic_payment_methods are mutually exclusive on Stripe\'s API.'
        );
    }

    @IsTest
    static void bankIntentIdempotencyNeverCollidesWithACardIntentForTheSameLinkAndAmount() {
        PayForceGatewayMock mock = new PayForceGatewayMock(
            200, '{"id":"' + INTENT + '","client_secret":"x_secret","status":"requires_capture"}'
        );
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeAdapter.createPaymentIntent(NC, 10, 'USD', 'Payment', 'link_token_x', 'pk_test', 'scope');
        String cardKey = mock.lastRequest.getHeader('Idempotency-Key');
        PayForceStripeAdapter.createBankPaymentIntent(NC, 10, 'USD', 'Payment', 'link_token_x', 'pk_test', 'scope');
        String bankKey = mock.lastRequest.getHeader('Idempotency-Key');
        Test.stopTest();

        Assert.areNotEqual(cardKey, bankKey,
            'A payer switching from Card to ACH on the same link must mint a fresh, bank-only intent, ' +
                'not replay the card one Stripe would otherwise recognise by an identical key.');
    }

    @IsTest
    static void retrievingAnIntentReadsBackTheSavedCardAndCustomer() {
        Test.setMock(
            HttpCalloutMock.class,
            new PayForceGatewayMock(200,
                '{"id":"' + INTENT + '","status":"requires_capture","amount":1234,"currency":"usd",' +
                    '"payment_method":"' + PAYMENT_METHOD_ID + '","customer":"' + CUSTOMER_ID + '"}'
            )
        );

        Test.startTest();
        PayForceStripeAdapter.IntentResult result = PayForceStripeAdapter.retrievePaymentIntent(NC, INTENT);
        Test.stopTest();

        Assert.areEqual(PAYMENT_METHOD_ID, result.paymentMethodId);
        Assert.areEqual(CUSTOMER_ID, result.customerId);
    }

    @IsTest
    static void retrievingAConfirmedBankIntentSucceedsWhileItIsStillProcessing() {
        // What a confirmed ACH intent reports here instead of requires_capture - see
        // createBankPaymentIntent's header on why this method has no held, manual-capture state.
        Test.setMock(
            HttpCalloutMock.class,
            new PayForceGatewayMock(200, '{"id":"' + INTENT + '","status":"processing","amount":1234}')
        );

        Test.startTest();
        PayForceStripeAdapter.IntentResult result = PayForceStripeAdapter.retrievePaymentIntent(NC, INTENT);
        Test.stopTest();

        Assert.isTrue(result.success,
            'A confirmed ACH debit is legitimately still processing - it must not be refused as incomplete.');
    }

    @IsTest
    static void chargingOffSessionAsksStripeToConfirmWithNobodyPresent() {
        PayForceGatewayMock mock = new PayForceGatewayMock(
            200, '{"id":"' + INTENT + '","status":"requires_capture","amount":1234}'
        );
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceStripeAdapter.chargeOffSession(NC, CUSTOMER_ID, PAYMENT_METHOD_ID, 12.34, 'USD', 'scope-1');
        Test.stopTest();

        Assert.isTrue(result.success, 'requires_capture is a healthy authorisation.');
        Map<String, String> form = formOf(mock.lastRequest);
        Assert.areEqual(CUSTOMER_ID, form.get('customer'));
        Assert.areEqual(PAYMENT_METHOD_ID, form.get('payment_method'));
        Assert.areEqual('true', form.get('off_session'));
        Assert.areEqual('true', form.get('confirm'));
        Assert.areEqual('manual', form.get('capture_method'), 'PayForceAutoCapture takes the money next, not this call.');
    }

    @IsTest
    static void chargingOffSessionReportsACardStripeRefusesWithNobodyPresent() {
        Test.setMock(
            HttpCalloutMock.class,
            new PayForceGatewayMock(402, '{"error":{"code":"card_declined","message":"Your card was declined."}}')
        );

        Test.startTest();
        PayForceGatewayService.AuthResult result =
            PayForceStripeAdapter.chargeOffSession(NC, CUSTOMER_ID, PAYMENT_METHOD_ID, 12.34, 'USD', 'scope-1');
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual('card_declined', result.responseCode);
    }
}
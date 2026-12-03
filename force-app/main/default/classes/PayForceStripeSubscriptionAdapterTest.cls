/**
 * Tests for PayForceStripeSubscriptionAdapter.
 *
 * Mirrors PayForceStripeAdapterTest's approach: assert on the request actually put on the wire, not
 * only on how the reply is interpreted, because a subtly wrong interval or amount here is a merchant
 * billed on the wrong cadence.
 */
@IsTest
private class PayForceStripeSubscriptionAdapterTest {

    private static final String NC = 'GatewayForce_Stripe_Sandbox';
    private static final String SESSION_ID = 'cs_test_Abc123';
    private static final String SUBSCRIPTION_ID = 'sub_test_Xyz789';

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

    private static String sessionJson() {
        return '{"id":"' + SESSION_ID + '","object":"checkout.session","url":"https://checkout.stripe.com/pay/' +
            SESSION_ID + '"}';
    }

    private static String subscriptionJson(String status) {
        return '{"id":"' + SUBSCRIPTION_ID + '","object":"subscription","status":"' + status +
            '","customer":"cus_test_123","current_period_end":1735689600}';
    }

    /** As subscriptionJson, plus the first item's price - chargeFullCycleNow's own amount source. */
    private static String subscriptionWithPriceJson(Long unitAmount, String currencyCode) {
        return '{"id":"' + SUBSCRIPTION_ID + '","object":"subscription","status":"active",' +
            '"customer":"cus_test_123","current_period_end":1735689600,' +
            '"items":{"data":[{"price":{"unit_amount":' + unitAmount + ',"currency":"' + currencyCode + '"}}]}}';
    }

    /**
     * Routes by which of chargeFullCycleNow's five Stripe endpoints was called - GET the
     * subscription, then POST an invoice item, an invoice, /finalize and /pay. Order matters:
     * /finalize and /pay both also match '/v1/invoices', so those two are checked first.
     */
    private class FullCycleMock implements HttpCalloutMock {
        String subscriptionResponseBody;
        List<HttpRequest> requests = new List<HttpRequest>();

        FullCycleMock(String subscriptionResponseBody) {
            this.subscriptionResponseBody = subscriptionResponseBody;
        }

        public HttpResponse respond(HttpRequest request) {
            requests.add(request);
            String endpoint = request.getEndpoint();
            HttpResponse response = new HttpResponse();
            response.setHeader('Content-Type', 'application/json');
            response.setStatusCode(200);
            if (endpoint.contains('/v1/subscriptions/')) {
                response.setBody(subscriptionResponseBody);
            } else if (endpoint.endsWith('/finalize')) {
                response.setBody('{"id":"in_test_1","status":"open"}');
            } else if (endpoint.endsWith('/pay')) {
                response.setBody('{"id":"in_test_1","status":"paid","amount_paid":99900,"currency":"usd"}');
            } else if (endpoint.contains('/v1/invoiceitems')) {
                response.setBody('{"id":"ii_test_1"}');
            } else if (endpoint.contains('/v1/invoices')) {
                response.setBody('{"id":"in_test_1","status":"draft"}');
            } else {
                response.setStatusCode(404);
                response.setBody('{"error":{"message":"unexpected endpoint: ' + endpoint + '"}}');
            }
            return response;
        }

        HttpRequest requestTo(String pathContains) {
            for (HttpRequest r : requests) {
                if (r.getEndpoint().contains(pathContains)) {
                    return r;
                }
            }
            return null;
        }
    }

    private static String errorJson(String message) {
        return '{"error":{"type":"invalid_request_error","message":"' + message + '"}}';
    }

    // ------------------------------------------------------------------ minor units

    @IsTest
    static void amountsTravelInTheCurrencysMinorUnit() {
        Test.startTest();
        Assert.areEqual(1234L, PayForceStripeSubscriptionAdapter.minorUnits(12.34, 'USD'), '12.34 USD is 1234 cents.');
        Assert.areEqual(1234L, PayForceStripeSubscriptionAdapter.minorUnits(1234, 'JPY'), 'Yen has no minor unit.');
        Test.stopTest();
    }

    // ------------------------------------------------------------------ createCheckoutSession

    @IsTest
    static void monthlySubscriptionSendsAOneMonthInterval() {
        PayForceGatewayMock mock = new PayForceGatewayMock(200, sessionJson());
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeSubscriptionAdapter.SubscriptionSessionResult result = PayForceStripeSubscriptionAdapter.createCheckoutSession(
            NC, 49.99, 'USD', 'Monthly', 'Test Merchant - PR-00001', 'https://example.com/success',
            'https://example.com/cancel', 'payer@example.com', null, null
        );
        Test.stopTest();

        Assert.isTrue(result.success, 'A 200 with a URL is a successful session.');
        Assert.areEqual(SESSION_ID, result.sessionId);
        Assert.isTrue(result.url.startsWith('https://checkout.stripe.com/'));

        HttpRequest sent = mock.lastRequest;
        Assert.isTrue(sent.getEndpoint().endsWith('/v1/checkout/sessions'));
        Assert.isTrue(sent.getEndpoint().startsWith('callout:'), 'The key must come from the Named Credential.');
        Assert.areEqual('POST', sent.getMethod());

        Map<String, String> form = formOf(sent);
        Assert.areEqual('subscription', form.get('mode'), 'A recurring payment must open a subscription-mode session.');
        Assert.areEqual('4999', form.get('line_items[0][price_data][unit_amount]'));
        Assert.areEqual('usd', form.get('line_items[0][price_data][currency]'));
        Assert.areEqual('month', form.get('line_items[0][price_data][recurring][interval]'));
        Assert.areEqual('1', form.get('line_items[0][price_data][recurring][interval_count]'));
        Assert.areEqual('payer@example.com', form.get('customer_email'));
    }

    @IsTest
    static void halfYearlySubscriptionBillsEverySixMonths() {
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, sessionJson()));

        Test.startTest();
        PayForceStripeSubscriptionAdapter.createCheckoutSession(
            NC, 100, 'USD', 'Half-Yearly', 'Half yearly plan', 'https://example.com/s', 'https://example.com/c',
            null, null, null
        );
        Test.stopTest();
    }

    @IsTest
    static void halfYearlyFormCarriesSixMonthIntervals() {
        PayForceGatewayMock mock = new PayForceGatewayMock(200, sessionJson());
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeSubscriptionAdapter.createCheckoutSession(
            NC, 100, 'USD', 'Half-Yearly', 'Half yearly plan', 'https://example.com/s', 'https://example.com/c',
            null, null, null
        );
        Test.stopTest();

        Map<String, String> form = formOf(mock.lastRequest);
        Assert.areEqual('month', form.get('line_items[0][price_data][recurring][interval]'));
        Assert.areEqual('6', form.get('line_items[0][price_data][recurring][interval_count]'),
            'Half-Yearly has no native Stripe interval, so it travels as six months.');
    }

    @IsTest
    static void yearlySubscriptionSendsAYearInterval() {
        PayForceGatewayMock mock = new PayForceGatewayMock(200, sessionJson());
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeSubscriptionAdapter.createCheckoutSession(
            NC, 500, 'USD', 'Yearly', 'Yearly plan', 'https://example.com/s', 'https://example.com/c',
            null, null, null
        );
        Test.stopTest();

        Map<String, String> form = formOf(mock.lastRequest);
        Assert.areEqual('year', form.get('line_items[0][price_data][recurring][interval]'));
        Assert.areEqual('1', form.get('line_items[0][price_data][recurring][interval_count]'));
    }

    @IsTest
    static void metadataCarriesTheSalesforceIdsForTheWebhookToCorrelate() {
        PayForceGatewayMock mock = new PayForceGatewayMock(200, sessionJson());
        Test.setMock(HttpCalloutMock.class, mock);

        Id fakeRecurringId = PayForceTestDataFactory.merchant().Id; // any real Id shape is fine here
        Id fakeRequestId = fakeRecurringId;

        Test.startTest();
        PayForceStripeSubscriptionAdapter.createCheckoutSession(
            NC, 10, 'USD', 'Monthly', 'desc', 'https://example.com/s', 'https://example.com/c',
            null, fakeRecurringId, fakeRequestId
        );
        Test.stopTest();

        Map<String, String> form = formOf(mock.lastRequest);
        Assert.areEqual(String.valueOf(fakeRecurringId), form.get('metadata[recurring_payment_id]'));
        Assert.areEqual(String.valueOf(fakeRequestId), form.get('metadata[payment_request_id]'));
    }

    @IsTest
    static void anUnrecognisedFrequencyFailsWithoutACallout() {
        PayForceGatewayMock mock = new PayForceGatewayMock(200, sessionJson());
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeSubscriptionAdapter.SubscriptionSessionResult result = PayForceStripeSubscriptionAdapter.createCheckoutSession(
            NC, 10, 'USD', 'Weekly', 'desc', 'https://example.com/s', 'https://example.com/c', null, null, null
        );
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isNotNull(result.errorMessage);
        Assert.areEqual(0, mock.callCount, 'An unsupported frequency must never reach Stripe.');
    }

    @IsTest
    static void aStripeErrorObjectIsSurfacedAsAFailure() {
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(400, errorJson('No such price.')));

        Test.startTest();
        PayForceStripeSubscriptionAdapter.SubscriptionSessionResult result = PayForceStripeSubscriptionAdapter.createCheckoutSession(
            NC, 10, 'USD', 'Monthly', 'desc', 'https://example.com/s', 'https://example.com/c', null, null, null
        );
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual('No such price.', result.errorMessage);
    }

    @IsTest
    static void sessionCreationSendsAnIdempotencyKey() {
        PayForceGatewayMock mock = new PayForceGatewayMock(200, sessionJson());
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeSubscriptionAdapter.createCheckoutSession(
            NC, 10, 'USD', 'Monthly', 'desc', 'https://example.com/s', 'https://example.com/c', null, null, null
        );
        Test.stopTest();

        Assert.isNotNull(mock.lastRequest.getHeader('Idempotency-Key'));
        Assert.isNull(mock.lastRequest.getHeader('Authorization'),
            'Apex must never set the key itself; the Named Credential owns that header.');
    }

    // ------------------------------------------------------------------ retrieveSubscription

    @IsTest
    static void retrieveSubscriptionParsesStatusAndPeriodEnd() {
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, subscriptionJson('active')));

        Test.startTest();
        PayForceStripeSubscriptionAdapter.SubscriptionResult result =
            PayForceStripeSubscriptionAdapter.retrieveSubscription(NC, SUBSCRIPTION_ID);
        Test.stopTest();

        Assert.isTrue(result.success);
        Assert.areEqual(SUBSCRIPTION_ID, result.subscriptionId);
        Assert.areEqual('cus_test_123', result.customerId);
        Assert.areEqual('active', result.status);
        Assert.isNotNull(result.currentPeriodEnd);
    }

    @IsTest
    static void retrieveSubscriptionReportsAFailureForAnUnknownId() {
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(404, errorJson('No such subscription.')));

        Test.startTest();
        PayForceStripeSubscriptionAdapter.SubscriptionResult result =
            PayForceStripeSubscriptionAdapter.retrieveSubscription(NC, 'sub_does_not_exist');
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual('No such subscription.', result.errorMessage);
    }

    // ------------------------------------------------------------------ cancelSubscription

    @IsTest
    static void cancelSubscriptionSendsADeleteToTheSubscriptionEndpoint() {
        PayForceGatewayMock mock = new PayForceGatewayMock(200, subscriptionJson('canceled'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeSubscriptionAdapter.SubscriptionResult result =
            PayForceStripeSubscriptionAdapter.cancelSubscription(NC, SUBSCRIPTION_ID);
        Test.stopTest();

        Assert.isTrue(result.success);
        Assert.areEqual('canceled', result.status);
        Assert.areEqual('DELETE', mock.lastRequest.getMethod());
        Assert.isTrue(mock.lastRequest.getEndpoint().endsWith('/v1/subscriptions/' + SUBSCRIPTION_ID));
    }

    // ------------------------------------------------------------------ chargeFullCycleNow

    @IsTest
    static void chargeFullCycleNowBillsThePlansOwnPriceAsAStandaloneInvoice() {
        FullCycleMock mock = new FullCycleMock(subscriptionWithPriceJson(99900L, 'usd'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeSubscriptionAdapter.InvoiceChargeResult result =
            PayForceStripeSubscriptionAdapter.chargeFullCycleNow(NC, SUBSCRIPTION_ID);
        Test.stopTest();

        Assert.isTrue(result.success, 'chargeFullCycleNow should succeed: ' + result.errorMessage);
        Assert.areEqual('in_test_1', result.invoiceId);
        Assert.areEqual(999.00, result.amount, 'The plan\'s full price, not a proration.');
        Assert.areEqual('usd', result.currencyCode);
        Assert.areEqual('paid', result.status);

        Assert.areEqual(5, mock.requests.size(), 'GET subscription, then POST item/invoice/finalize/pay.');
        Assert.areEqual('GET', mock.requests[0].getMethod());
        Assert.isTrue(mock.requests[0].getEndpoint().endsWith('/v1/subscriptions/' + SUBSCRIPTION_ID));

        Assert.areEqual('POST', mock.requests[1].getMethod());
        Assert.isTrue(mock.requests[1].getEndpoint().contains('/v1/invoiceitems'));
        Map<String, String> itemForm = formOf(mock.requests[1]);
        Assert.areEqual(SUBSCRIPTION_ID, itemForm.get('subscription'));
        Assert.areEqual('99900', itemForm.get('amount'), 'The subscription\'s own price, verbatim - never a duplicated amount.');
        Assert.areEqual('usd', itemForm.get('currency'));

        Assert.areEqual('POST', mock.requests[2].getMethod());
        Assert.isTrue(mock.requests[2].getEndpoint().endsWith('/v1/invoices'));
        Assert.areEqual('charge_automatically', formOf(mock.requests[2]).get('collection_method'));

        Assert.isTrue(mock.requests[3].getEndpoint().endsWith('/v1/invoices/in_test_1/finalize'));
        Assert.isTrue(mock.requests[4].getEndpoint().endsWith('/v1/invoices/in_test_1/pay'));
    }

    @IsTest
    static void chargeFullCycleNowFailsCleanlyWhenTheSubscriptionHasNoPrice() {
        FullCycleMock mock = new FullCycleMock(subscriptionJson('active')); // no items/price on this shape
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeSubscriptionAdapter.InvoiceChargeResult result =
            PayForceStripeSubscriptionAdapter.chargeFullCycleNow(NC, SUBSCRIPTION_ID);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isTrue(result.errorMessage.contains('no price'), result.errorMessage);
        Assert.areEqual(1, mock.requests.size(), 'Nothing is invoiced once there is no price to invoice for.');
    }

    // ------------------------------------------------------------------ retrieveCheckoutSession

    private static String expandedSessionJson(String interval, String intervalCount) {
        return '{"id":"' + SESSION_ID + '","amount_total":4999,"currency":"usd",' +
            '"customer_email":"payer@example.com","line_items":{"data":[{"price":{"recurring":' +
            '{"interval":"' + interval + '","interval_count":"' + intervalCount + '"}}}]}}';
    }

    @IsTest
    static void retrieveCheckoutSessionParsesAmountCurrencyAndFrequency() {
        PayForceGatewayMock mock = new PayForceGatewayMock(200, expandedSessionJson('month', '1'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeSubscriptionAdapter.CheckoutSessionResult result =
            PayForceStripeSubscriptionAdapter.retrieveCheckoutSession(NC, SESSION_ID);
        Test.stopTest();

        Assert.isTrue(result.success);
        Assert.areEqual(49.99, result.amount);
        Assert.areEqual('usd', result.currencyCode);
        Assert.areEqual('Monthly', result.frequency);
        Assert.areEqual('payer@example.com', result.customerEmail);
        Assert.isTrue(mock.lastRequest.getEndpoint().contains('expand%5B%5D=line_items.data.price')
            || mock.lastRequest.getEndpoint().contains('expand[]=line_items.data.price'),
            'Without the expand the recurring interval is never in the response at all.');
    }

    @IsTest
    static void retrieveCheckoutSessionReadsHalfYearlyBackFromSixMonthIntervals() {
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, expandedSessionJson('month', '6')));

        Test.startTest();
        PayForceStripeSubscriptionAdapter.CheckoutSessionResult result =
            PayForceStripeSubscriptionAdapter.retrieveCheckoutSession(NC, SESSION_ID);
        Test.stopTest();

        Assert.areEqual('Half-Yearly', result.frequency);
    }

    @IsTest
    static void retrieveCheckoutSessionReportsAFailureForAnUnknownId() {
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(404, errorJson('No such checkout.session.')));

        Test.startTest();
        PayForceStripeSubscriptionAdapter.CheckoutSessionResult result =
            PayForceStripeSubscriptionAdapter.retrieveCheckoutSession(NC, 'cs_does_not_exist');
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual('No such checkout.session.', result.errorMessage);
    }

    // ------------------------------------------------------------------ createSetupIntent

    private static String setupIntentJson() {
        return '{"id":"seti_test_123","object":"setup_intent","client_secret":"seti_test_123_secret_abc"}';
    }

    @IsTest
    static void createSetupIntentPostsTheCustomerAndOffSessionUsage() {
        PayForceGatewayMock mock = new PayForceGatewayMock(200, setupIntentJson());
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeSubscriptionAdapter.SetupIntentResult result =
            PayForceStripeSubscriptionAdapter.createSetupIntent(NC, 'cus_test_123');
        Test.stopTest();

        Assert.isTrue(result.success);
        Assert.areEqual('seti_test_123_secret_abc', result.clientSecret);
        Assert.isTrue(mock.lastRequest.getEndpoint().endsWith('/v1/setup_intents'));
        Map<String, String> form = formOf(mock.lastRequest);
        Assert.areEqual('cus_test_123', form.get('customer'));
        Assert.areEqual('off_session', form.get('usage'),
            'Every future renewal charges this instrument with nobody at the browser.');
    }

    @IsTest
    static void createSetupIntentSurfacesAStripeError() {
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(402, errorJson('Your card was declined.')));

        Test.startTest();
        PayForceStripeSubscriptionAdapter.SetupIntentResult result =
            PayForceStripeSubscriptionAdapter.createSetupIntent(NC, 'cus_test_123');
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual('Your card was declined.', result.errorMessage);
    }

    // ------------------------------------------------------------------ createSubscription

    private static String subscriptionCreateJson(String status, String piStatus, String piSecret) {
        String pi = (piStatus == null) ? 'null' :
            '{"status":"' + piStatus + '","client_secret":"' + piSecret + '"}';
        return '{"id":"' + SUBSCRIPTION_ID + '","customer":"cus_test_123","status":"' + status + '",' +
            '"latest_invoice":{"id":"in_test_1","payment_intent":' + pi + '}}';
    }

    @IsTest
    static void createSubscriptionSendsTheInlinePriceAndTheLinkTokenAsMetadata() {
        PayForceGatewayMock mock = new PayForceGatewayMock(200, subscriptionCreateJson('active', 'succeeded', 'pi_secret'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeSubscriptionAdapter.SubscriptionCreateResult result = PayForceStripeSubscriptionAdapter.createSubscription(
            NC, 'cus_test_123', 'pm_test_456', 49.99, 'USD', 'Monthly', 'Test Merchant - PR-00001', 'lnk_test_token'
        );
        Test.stopTest();

        Assert.isTrue(result.success, 'An active subscription with a succeeded first invoice is a success.');
        Assert.areEqual(SUBSCRIPTION_ID, result.subscriptionId);
        Assert.isTrue(mock.lastRequest.getEndpoint().endsWith('/v1/subscriptions'));

        Map<String, String> form = formOf(mock.lastRequest);
        Assert.areEqual('cus_test_123', form.get('customer'));
        Assert.areEqual('pm_test_456', form.get('default_payment_method'));
        Assert.areEqual('4999', form.get('items[0][price_data][unit_amount]'));
        Assert.areEqual('month', form.get('items[0][price_data][recurring][interval]'));
        Assert.areEqual('default_incomplete', form.get('payment_behavior'));
        Assert.areEqual('lnk_test_token', form.get('metadata[payment_link_token]'),
            'The webhook correlates by this token - see PayForceRecurringWebhookEventHandler.applySubscriptionCreated.');
        Assert.areEqual('latest_invoice.confirmation_secret', form.get('expand[0]'),
            'The client secret lives here on this account\'s current Stripe API version, not on payment_intent.');
    }

    /** Captures every request in order, so a test can compare the product-creation call across
     *  two separate createSubscription invocations for the same link. */
    private class RecordingMock implements HttpCalloutMock {
        List<HttpRequest> requests = new List<HttpRequest>();
        String subscriptionBody = subscriptionCreateJson('active', 'succeeded', 'pi_secret');

        public HttpResponse respond(HttpRequest request) {
            requests.add(request);
            HttpResponse response = new HttpResponse();
            response.setHeader('Content-Type', 'application/json');
            response.setStatusCode(200);
            response.setBody(request.getEndpoint().contains('/v1/products')
                ? '{"id":"prod_test_1"}' : subscriptionBody);
            return response;
        }

        HttpRequest productRequest(Integer occurrence) {
            Integer seen = 0;
            for (HttpRequest r : requests) {
                if (r.getEndpoint().contains('/v1/products')) {
                    seen++;
                    if (seen == occurrence) {
                        return r;
                    }
                }
            }
            return null;
        }
    }

    /**
     * Regression coverage for a real production bug: without an Idempotency-Key on the product
     * call, a retried "Pay securely" click minted a second Product with a different id, so
     * createSubscription's own Idempotency-Key (same link, now a genuinely different request body)
     * collided with the first attempt's - Stripe answered "Keys for idempotent requests can only
     * be used with the same parameters they were first used with" on every retry afterwards,
     * regardless of how correct the rest of the code was. Confirmed against a real Stripe test-mode
     * account before this fix.
     */
    @IsTest
    static void aRetriedSubscriptionCreateSendsTheSameIdempotencyKeyForTheProduct() {
        RecordingMock mock = new RecordingMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeSubscriptionAdapter.createSubscription(
            NC, 'cus_test_123', 'pm_test_456', 10, 'USD', 'Monthly', 'attempt one', 'lnk_retry_token'
        );
        PayForceStripeSubscriptionAdapter.createSubscription(
            NC, 'cus_test_123', 'pm_test_456', 10, 'USD', 'Monthly', 'attempt two - different text', 'lnk_retry_token'
        );
        Test.stopTest();

        HttpRequest first = mock.productRequest(1);
        HttpRequest second = mock.productRequest(2);
        Assert.isNotNull(first);
        Assert.isNotNull(second);
        Assert.areEqual(
            first.getHeader('Idempotency-Key'), second.getHeader('Idempotency-Key'),
            'Scoped to the link alone, not the description - so a retry replays the same product ' +
                'instead of minting a second one that would poison the subscription create.'
        );
    }

    @IsTest
    static void createSubscriptionRequiringActionIsNotReportedAsAFailure() {
        Test.setMock(HttpCalloutMock.class,
            new PayForceGatewayMock(200, subscriptionCreateJson('incomplete', 'requires_action', 'pi_secret_abc'))
        );

        Test.startTest();
        PayForceStripeSubscriptionAdapter.SubscriptionCreateResult result = PayForceStripeSubscriptionAdapter.createSubscription(
            NC, 'cus_test_123', 'pm_test_456', 10, 'USD', 'Monthly', null, 'lnk_test_token'
        );
        Test.stopTest();

        Assert.isFalse(result.success, 'Not yet active - the first charge still needs authentication.');
        Assert.areEqual('requires_action', result.paymentIntentStatus);
        Assert.areEqual('pi_secret_abc', result.paymentIntentClientSecret);
        Assert.isNull(result.errorMessage, 'requires_action is a next step for the caller, not an error to show the payer.');
    }

    /**
     * The shape this account's current Stripe API version actually returns - confirmed against a
     * real test-mode subscription, not assumed: latest_invoice carries no payment_intent at all
     * until one is confirmed into existence, only confirmation_secret. Regression coverage for the
     * "Could not start the subscription: The subscription could not be started." failure this caused
     * before createSubscription read confirmation_secret too.
     */
    @IsTest
    static void createSubscriptionReadsTheClientSecretFromConfirmationSecretOnCurrentApiVersions() {
        String json = '{"id":"' + SUBSCRIPTION_ID + '","customer":"cus_test_123","status":"incomplete",' +
            '"latest_invoice":{"id":"in_test_1","attempted":false,' +
            '"confirmation_secret":{"client_secret":"pi_secret_from_confirmation_secret","type":"payment_intent"}}}';
        Test.setMock(HttpCalloutMock.class, new PayForceGatewayMock(200, json));

        Test.startTest();
        PayForceStripeSubscriptionAdapter.SubscriptionCreateResult result = PayForceStripeSubscriptionAdapter.createSubscription(
            NC, 'cus_test_123', 'pm_test_456', 15, 'USD', 'Monthly', null, 'lnk_test_token'
        );
        Test.stopTest();

        Assert.isFalse(result.success, 'incomplete with nothing yet confirmed is not active.');
        Assert.areEqual('pi_secret_from_confirmation_secret', result.paymentIntentClientSecret);
        Assert.isNull(result.errorMessage,
            'A client secret to confirm is the normal next step on this API version, not a failure.');
    }

    /** POST /v1/subscriptions has no product_data shorthand - see createSubscription's own header. */
    private class ProductFailsMock implements HttpCalloutMock {
        public HttpResponse respond(HttpRequest request) {
            HttpResponse response = new HttpResponse();
            response.setHeader('Content-Type', 'application/json');
            if (request.getEndpoint().contains('/v1/products')) {
                response.setStatusCode(402);
                response.setBody('{"error":{"message":"Your account cannot currently make live charges."}}');
            } else {
                response.setStatusCode(200);
                response.setBody('{"id":"unexpected"}');
            }
            return response;
        }
    }

    /**
     * Stripe's own message is what comes back now, not a generic placeholder - a real idempotency
     * conflict on this exact call (see aRetriedSubscriptionCreateSendsTheSameIdempotencyKeyForTheProduct's
     * own header) was swallowed into "Stripe did not return a product to bill against" before this,
     * costing a live debugging round trip to diagnose from the outside.
     */
    @IsTest
    static void createSubscriptionReportsStripesOwnMessageWhenTheProductCannotBeCreated() {
        ProductFailsMock mock = new ProductFailsMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeSubscriptionAdapter.SubscriptionCreateResult result = PayForceStripeSubscriptionAdapter.createSubscription(
            NC, 'cus_test_123', 'pm_test_456', 10, 'USD', 'Monthly', null, 'lnk_test_token'
        );
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual('Your account cannot currently make live charges.', result.errorMessage);
    }

    @IsTest
    static void createSubscriptionWithAnUnrecognisedFrequencyFailsWithoutACallout() {
        PayForceGatewayMock mock = new PayForceGatewayMock(200, subscriptionCreateJson('active', 'succeeded', 'x'));
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceStripeSubscriptionAdapter.SubscriptionCreateResult result = PayForceStripeSubscriptionAdapter.createSubscription(
            NC, 'cus_test_123', 'pm_test_456', 10, 'USD', 'Weekly', null, 'lnk_test_token'
        );
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual(0, mock.callCount, 'An unsupported frequency must never reach Stripe.');
    }
}
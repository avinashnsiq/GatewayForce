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
}

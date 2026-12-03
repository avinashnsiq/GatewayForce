/**
 * Tests for PayForceRecurringCheckoutController - the on-page sibling of getRecurringCheckoutUrl.
 *
 * Every scenario reads a Payment_Link__c raised the way PayForceRecurringPaymentService.startRecurringPayment
 * raises one - a Stripe Checkout Session id in Link_Token__c - because prepareRecurringSetup and
 * confirmRecurringSetup both read the subscription's amount, currency and billing interval back from
 * that session rather than from Recurring_Payment__c (see the class header for why).
 */
@IsTest
private class PayForceRecurringCheckoutControllerTest {

    private static final String SESSION_ID = 'cs_test_OnPage001';
    private static final String CUSTOMER_ID = 'cus_test_OnPage001';

    /** Routes a mocked response by which Stripe endpoint was called - five different ones in the
     *  full prepare+confirm round trip, which a single fixed-response mock cannot serve at once. */
    private class MultiEndpointMock implements HttpCalloutMock {
        Integer sessionCalls = 0;
        Integer customerCalls = 0;
        Integer setupIntentCalls = 0;
        Integer productCalls = 0;
        Integer subscriptionCalls = 0;
        HttpRequest lastSubscriptionRequest;
        /** Overridable so confirmRecurringSetupSurfacesRequiresActionWithoutFailing can swap only
         *  this one response without duplicating the other endpoints' routing. */
        String subscriptionResponseBody = subscriptionCreateJson();

        public HttpResponse respond(HttpRequest request) {
            HttpResponse response = new HttpResponse();
            response.setHeader('Content-Type', 'application/json');
            response.setStatusCode(200);
            String endpoint = request.getEndpoint();
            if (endpoint.contains('/v1/checkout/sessions/')) {
                sessionCalls++;
                response.setBody(sessionJson());
            } else if (endpoint.contains('/v1/customers')) {
                customerCalls++;
                response.setBody('{"id":"' + CUSTOMER_ID + '","object":"customer"}');
            } else if (endpoint.contains('/v1/setup_intents')) {
                setupIntentCalls++;
                response.setBody('{"id":"seti_test_1","object":"setup_intent","client_secret":"seti_test_1_secret"}');
            } else if (endpoint.contains('/v1/products')) {
                productCalls++;
                response.setBody('{"id":"prod_test_1","object":"product"}');
            } else if (endpoint.endsWith('/v1/subscriptions')) {
                subscriptionCalls++;
                lastSubscriptionRequest = request;
                response.setBody(subscriptionResponseBody);
            } else {
                response.setStatusCode(404);
                response.setBody('{"error":{"message":"unexpected endpoint"}}');
            }
            return response;
        }
    }

    private static String sessionJson() {
        return '{"id":"' + SESSION_ID + '","amount_total":4999,"currency":"usd",' +
            '"customer_email":"payer@example.com","line_items":{"data":[{"price":{"recurring":' +
            '{"interval":"month","interval_count":1}}}]}}';
    }

    private static String subscriptionCreateJson() {
        return '{"id":"sub_test_OnPage001","customer":"' + CUSTOMER_ID + '","status":"active",' +
            '"latest_invoice":{"id":"in_test_1","payment_intent":{"status":"succeeded","client_secret":"pi_secret"}}}';
    }

    private static String requiresActionSubscriptionJson() {
        return '{"id":"sub_test_OnPage001","customer":"' + CUSTOMER_ID + '","status":"incomplete",' +
            '"latest_invoice":{"id":"in_test_1","payment_intent":{"status":"requires_action",' +
            '"client_secret":"pi_secret_needs_3ds"}}}';
    }

    private static Payment_Link__c recurringLink() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true, 'Stripe');
        update new Gateway_Connection__c(Id = gateway.Id, Publishable_Key__c = 'pk_test_123');
        Payment_Request__c request = PayForceTestDataFactory.request(merchant, 49.99);
        return PayForceTestDataFactory.link(request, SESSION_ID);
    }

    // ------------------------------------------------------------------ prepareRecurringSetup

    @IsTest
    static void prepareRecurringSetupOnAValidLinkReturnsASetupIntentClientSecret() {
        Payment_Link__c link = recurringLink();
        MultiEndpointMock mock = new MultiEndpointMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceRecurringCheckoutController.RecurringSetupResult result =
            PayForceRecurringCheckoutController.prepareRecurringSetup(link.Link_Token__c);
        Test.stopTest();

        Assert.isTrue(result.success);
        Assert.areEqual('seti_test_1_secret', result.clientSecret);
        Assert.areEqual('pk_test_123', result.publishableKey);
        Assert.areEqual(49.99, result.amount);
        Assert.areEqual('usd', result.currencyCode);
        Assert.areEqual('Monthly', result.frequency);
        Assert.areEqual(CUSTOMER_ID, result.customerId);
        Assert.areEqual(1, mock.sessionCalls);
        Assert.areEqual(1, mock.customerCalls);
        Assert.areEqual(1, mock.setupIntentCalls);
        Assert.areEqual(0, mock.subscriptionCalls, 'Only confirmRecurringSetup creates the Subscription.');
    }

    @IsTest
    static void prepareRecurringSetupRefusesABlankToken() {
        Test.startTest();
        PayForceRecurringCheckoutController.RecurringSetupResult result =
            PayForceRecurringCheckoutController.prepareRecurringSetup('');
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isNotNull(result.errorMessage);
    }

    @IsTest
    static void prepareRecurringSetupRefusesAnAlreadyUsedLink() {
        Payment_Link__c link = recurringLink();
        update new Payment_Link__c(Id = link.Id, Use_Count__c = 1);

        Test.startTest();
        PayForceRecurringCheckoutController.RecurringSetupResult result =
            PayForceRecurringCheckoutController.prepareRecurringSetup(link.Link_Token__c);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual(
            'This recurring payment has already been set up, or is no longer active.', result.errorMessage
        );
    }

    @IsTest
    static void prepareRecurringSetupRefusesATokenNoLinkCarries() {
        Test.startTest();
        PayForceRecurringCheckoutController.RecurringSetupResult result =
            PayForceRecurringCheckoutController.prepareRecurringSetup('pf_link_does_not_exist');
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isNotNull(result.errorMessage);
    }

    @IsTest
    static void prepareRecurringSetupRefusesAVoidedLink() {
        Payment_Link__c link = recurringLink();
        update new Payment_Link__c(Id = link.Id, Status__c = 'Voided');

        Test.startTest();
        PayForceRecurringCheckoutController.RecurringSetupResult result =
            PayForceRecurringCheckoutController.prepareRecurringSetup(link.Link_Token__c);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual(
            'This recurring payment has already been set up, or is no longer active.', result.errorMessage
        );
    }

    @IsTest
    static void prepareRecurringSetupRefusesAnExpiredLink() {
        Payment_Link__c link = recurringLink();
        update new Payment_Link__c(Id = link.Id, Expiry_Date__c = System.now().addDays(-1));

        Test.startTest();
        PayForceRecurringCheckoutController.RecurringSetupResult result =
            PayForceRecurringCheckoutController.prepareRecurringSetup(link.Link_Token__c);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual(
            'This recurring payment has already been set up, or is no longer active.', result.errorMessage
        );
    }

    @IsTest
    static void prepareRecurringSetupReportsWhenTheMerchantHasNoActiveGateway() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        // No Gateway_Connection__c at all for this merchant.
        Payment_Request__c request = PayForceTestDataFactory.request(merchant, 49.99);
        Payment_Link__c link = PayForceTestDataFactory.link(request, SESSION_ID + '_nogw');

        Test.startTest();
        PayForceRecurringCheckoutController.RecurringSetupResult result =
            PayForceRecurringCheckoutController.prepareRecurringSetup(link.Link_Token__c);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isNotNull(result.errorMessage);
    }

    @IsTest
    static void prepareRecurringSetupRefusesANonStripeGateway() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(merchant, true, 'Authorize.Net');
        Payment_Request__c request = PayForceTestDataFactory.request(merchant, 49.99);
        Payment_Link__c link = PayForceTestDataFactory.link(request, SESSION_ID + '_notstripe');

        Test.startTest();
        PayForceRecurringCheckoutController.RecurringSetupResult result =
            PayForceRecurringCheckoutController.prepareRecurringSetup(link.Link_Token__c);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual('Recurring payments through GatewayForce are only wired for Stripe.', result.errorMessage);
    }

    /** A mock that only ever answers the Checkout Session GET, and always with an error - the
     *  shape a Stripe outage or a deleted session would take. */
    private class SessionFailsMock implements HttpCalloutMock {
        public HttpResponse respond(HttpRequest request) {
            HttpResponse response = new HttpResponse();
            response.setHeader('Content-Type', 'application/json');
            response.setStatusCode(404);
            response.setBody('{"error":{"message":"No such checkout.session."}}');
            return response;
        }
    }

    @IsTest
    static void prepareRecurringSetupReportsWhenTheSessionCannotBeRead() {
        Payment_Link__c link = recurringLink();
        Test.setMock(HttpCalloutMock.class, new SessionFailsMock());

        Test.startTest();
        PayForceRecurringCheckoutController.RecurringSetupResult result =
            PayForceRecurringCheckoutController.prepareRecurringSetup(link.Link_Token__c);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isTrue(result.errorMessage.startsWith('Could not open this subscription:'));
    }

    /** Routes the session GET normally but fails every other endpoint - isolates the customer and
     *  setup-intent failure branches from each other. */
    private class FailsAfterSessionMock implements HttpCalloutMock {
        public HttpResponse respond(HttpRequest request) {
            HttpResponse response = new HttpResponse();
            response.setHeader('Content-Type', 'application/json');
            if (request.getEndpoint().contains('/v1/checkout/sessions/')) {
                response.setStatusCode(200);
                response.setBody(sessionJson());
            } else {
                response.setStatusCode(402);
                response.setBody('{"error":{"message":"Your account cannot currently make live charges."}}');
            }
            return response;
        }
    }

    @IsTest
    static void prepareRecurringSetupReportsWhenTheCustomerCannotBeCreated() {
        Payment_Link__c link = recurringLink();
        Test.setMock(HttpCalloutMock.class, new FailsAfterSessionMock());

        Test.startTest();
        PayForceRecurringCheckoutController.RecurringSetupResult result =
            PayForceRecurringCheckoutController.prepareRecurringSetup(link.Link_Token__c);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isTrue(result.errorMessage.startsWith('Could not prepare this subscription:'));
    }

    /** Routes the session GET and the customer POST normally, fails everything else - isolates the
     *  setup-intent failure branch. */
    private class FailsAfterCustomerMock implements HttpCalloutMock {
        public HttpResponse respond(HttpRequest request) {
            HttpResponse response = new HttpResponse();
            response.setHeader('Content-Type', 'application/json');
            String endpoint = request.getEndpoint();
            if (endpoint.contains('/v1/checkout/sessions/')) {
                response.setStatusCode(200);
                response.setBody(sessionJson());
            } else if (endpoint.contains('/v1/customers')) {
                response.setStatusCode(200);
                response.setBody('{"id":"' + CUSTOMER_ID + '","object":"customer"}');
            } else {
                response.setStatusCode(402);
                response.setBody('{"error":{"message":"Your account cannot currently make live charges."}}');
            }
            return response;
        }
    }

    @IsTest
    static void prepareRecurringSetupReportsWhenTheSetupIntentCannotBeCreated() {
        Payment_Link__c link = recurringLink();
        Test.setMock(HttpCalloutMock.class, new FailsAfterCustomerMock());

        Test.startTest();
        PayForceRecurringCheckoutController.RecurringSetupResult result =
            PayForceRecurringCheckoutController.prepareRecurringSetup(link.Link_Token__c);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isTrue(result.errorMessage.startsWith('Could not prepare this subscription:'));
    }

    // ------------------------------------------------------------------ confirmRecurringSetup

    @IsTest
    static void confirmRecurringSetupCreatesTheSubscriptionOnSuccess() {
        Payment_Link__c link = recurringLink();
        MultiEndpointMock mock = new MultiEndpointMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceRecurringCheckoutController.RecurringConfirmResult result =
            PayForceRecurringCheckoutController.confirmRecurringSetup(link.Link_Token__c, CUSTOMER_ID, 'pm_test_1');
        Test.stopTest();

        Assert.isTrue(result.success);
        Assert.isFalse(result.requiresAction);
        Assert.areEqual(1, mock.subscriptionCalls);

        Map<String, String> form = new Map<String, String>();
        for (String pair : mock.lastSubscriptionRequest.getBody().split('&')) {
            List<String> kv = pair.split('=');
            form.put(EncodingUtil.urlDecode(kv[0], 'UTF-8'), kv.size() > 1 ? EncodingUtil.urlDecode(kv[1], 'UTF-8') : '');
        }
        Assert.areEqual(link.Link_Token__c, form.get('metadata[payment_link_token]'),
            'The webhook correlates by this token - see applySubscriptionCreated.');
        Assert.areEqual('pm_test_1', form.get('default_payment_method'));
        Assert.areEqual('prod_test_1', form.get('items[0][price_data][product]'),
            'POST /v1/subscriptions has no product_data shorthand - a real Product must be minted first.');
        Assert.areEqual(1, mock.productCalls);
    }

    @IsTest
    static void confirmRecurringSetupSurfacesRequiresActionWithoutFailing() {
        Payment_Link__c link = recurringLink();
        MultiEndpointMock mock = new MultiEndpointMock();
        mock.subscriptionResponseBody = requiresActionSubscriptionJson();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceRecurringCheckoutController.RecurringConfirmResult result =
            PayForceRecurringCheckoutController.confirmRecurringSetup(link.Link_Token__c, CUSTOMER_ID, 'pm_test_1');
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isTrue(result.requiresAction, 'The first charge needs its own authentication step - not an error.');
        Assert.areEqual('pi_secret_needs_3ds', result.paymentIntentClientSecret);
    }

    @IsTest
    static void confirmRecurringSetupRefusesWithoutAPaymentMethod() {
        Payment_Link__c link = recurringLink();
        MultiEndpointMock mock = new MultiEndpointMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceRecurringCheckoutController.RecurringConfirmResult result =
            PayForceRecurringCheckoutController.confirmRecurringSetup(link.Link_Token__c, CUSTOMER_ID, null);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isNotNull(result.errorMessage);
        Assert.areEqual(0, mock.subscriptionCalls, 'Refused before any callout is made.');
    }

    @IsTest
    static void confirmRecurringSetupRefusesAnAlreadyUsedLink() {
        Payment_Link__c link = recurringLink();
        update new Payment_Link__c(Id = link.Id, Use_Count__c = 1);
        MultiEndpointMock mock = new MultiEndpointMock();
        Test.setMock(HttpCalloutMock.class, mock);

        Test.startTest();
        PayForceRecurringCheckoutController.RecurringConfirmResult result =
            PayForceRecurringCheckoutController.confirmRecurringSetup(link.Link_Token__c, CUSTOMER_ID, 'pm_test_1');
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.areEqual(0, mock.subscriptionCalls);
    }

    @IsTest
    static void confirmRecurringSetupRefusesATokenNoLinkCarries() {
        Test.startTest();
        PayForceRecurringCheckoutController.RecurringConfirmResult result =
            PayForceRecurringCheckoutController.confirmRecurringSetup('pf_link_does_not_exist', CUSTOMER_ID, 'pm_test_1');
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isNotNull(result.errorMessage);
    }

    @IsTest
    static void confirmRecurringSetupReportsWhenTheMerchantHasNoActiveGateway() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Payment_Request__c request = PayForceTestDataFactory.request(merchant, 49.99);
        Payment_Link__c link = PayForceTestDataFactory.link(request, SESSION_ID + '_confirmnogw');

        Test.startTest();
        PayForceRecurringCheckoutController.RecurringConfirmResult result =
            PayForceRecurringCheckoutController.confirmRecurringSetup(link.Link_Token__c, CUSTOMER_ID, 'pm_test_1');
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isNotNull(result.errorMessage);
    }

    @IsTest
    static void confirmRecurringSetupReportsWhenTheSessionCannotBeRead() {
        Payment_Link__c link = recurringLink();
        Test.setMock(HttpCalloutMock.class, new SessionFailsMock());

        Test.startTest();
        PayForceRecurringCheckoutController.RecurringConfirmResult result =
            PayForceRecurringCheckoutController.confirmRecurringSetup(link.Link_Token__c, CUSTOMER_ID, 'pm_test_1');
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isTrue(result.errorMessage.startsWith('Could not confirm this subscription:'));
    }

    /** A mock that answers the session and product endpoints normally but fails the subscription
     *  create itself with no client secret at all - a genuine decline, not a confirmation step. */
    private class SubscriptionOutrightFailsMock implements HttpCalloutMock {
        public HttpResponse respond(HttpRequest request) {
            HttpResponse response = new HttpResponse();
            response.setHeader('Content-Type', 'application/json');
            String endpoint = request.getEndpoint();
            if (endpoint.contains('/v1/checkout/sessions/')) {
                response.setStatusCode(200);
                response.setBody(sessionJson());
            } else if (endpoint.contains('/v1/products')) {
                response.setStatusCode(200);
                response.setBody('{"id":"prod_test_1"}');
            } else if (endpoint.endsWith('/v1/subscriptions')) {
                response.setStatusCode(402);
                response.setBody('{"error":{"message":"Your card was declined."}}');
            } else {
                response.setStatusCode(404);
                response.setBody('{"error":{"message":"unexpected endpoint"}}');
            }
            return response;
        }
    }

    @IsTest
    static void confirmRecurringSetupReportsAnOutrightDecline() {
        Payment_Link__c link = recurringLink();
        Test.setMock(HttpCalloutMock.class, new SubscriptionOutrightFailsMock());

        Test.startTest();
        PayForceRecurringCheckoutController.RecurringConfirmResult result =
            PayForceRecurringCheckoutController.confirmRecurringSetup(link.Link_Token__c, CUSTOMER_ID, 'pm_test_1');
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isFalse(result.requiresAction, 'No client secret to confirm - this is a genuine decline.');
        Assert.isTrue(result.errorMessage.startsWith('Could not start the subscription:'));
    }
}

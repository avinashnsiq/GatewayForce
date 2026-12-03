/**
 * Tests for PayForceAutoChargeTestService - the Sandbox-only "run it now" tool for EMI Auto-Charge
 * and Recurring Payment renewal. Focuses on the tool's own job: listing only Sandbox-eligible plans,
 * refusing to run against a Live gateway, and handing off to the real, unmodified code paths
 * (PayForceEmiAutoChargeService.chargeDue and PayForceStripeSubscriptionAdapter.chargeFullCycleNow)
 * when it is allowed to proceed.
 */
@IsTest
private class PayForceAutoChargeTestServiceTest {

    private static final String CUSTOMER_ID = 'cus_test_autochargetool';
    private static final String PAYMENT_METHOD_ID = 'pm_test_autochargetool';
    private static final String SUBSCRIPTION_ID = 'sub_test_autochargetool';
    private static final Decimal AMOUNT = 1200;

    /** Routes a mocked response by which Stripe endpoint was called. */
    private class ChargeMock implements HttpCalloutMock {
        Integer chargeStatusCode;
        String chargeBody;
        Integer captureStatusCode;
        String captureBody;

        ChargeMock(Integer chargeStatusCode, String chargeBody, Integer captureStatusCode, String captureBody) {
            this.chargeStatusCode = chargeStatusCode;
            this.chargeBody = chargeBody;
            this.captureStatusCode = captureStatusCode;
            this.captureBody = captureBody;
        }

        public HttpResponse respond(HttpRequest request) {
            HttpResponse response = new HttpResponse();
            response.setHeader('Content-Type', 'application/json');
            if (request.getEndpoint().contains('/capture')) {
                response.setStatusCode(captureStatusCode);
                response.setBody(captureBody);
            } else {
                response.setStatusCode(chargeStatusCode);
                response.setBody(chargeBody);
            }
            return response;
        }
    }

    /**
     * Routes by which of the five Stripe endpoints PayForceStripeSubscriptionAdapter.chargeFullCycleNow
     * calls in turn - GET the subscription, then POST an invoice item, an invoice, /finalize and /pay.
     * Order matters in the if/else below: /finalize and /pay both also match '/v1/invoices', so those
     * two are checked first.
     */
    private class FullCycleChargeMock implements HttpCalloutMock {
        public HttpResponse respond(HttpRequest request) {
            String endpoint = request.getEndpoint();
            HttpResponse response = new HttpResponse();
            response.setHeader('Content-Type', 'application/json');
            response.setStatusCode(200);
            if (endpoint.contains('/v1/subscriptions/')) {
                response.setBody(
                    '{"id":"' + SUBSCRIPTION_ID + '","status":"active","customer":"' + CUSTOMER_ID + '",'
                        + '"current_period_end":1735689600,'
                        + '"items":{"data":[{"price":{"unit_amount":99900,"currency":"usd"}}]}}'
                );
            } else if (endpoint.endsWith('/finalize')) {
                response.setBody('{"id":"in_test_autochargetool","status":"open"}');
            } else if (endpoint.endsWith('/pay')) {
                response.setBody('{"id":"in_test_autochargetool","status":"paid","amount_paid":99900,"currency":"usd"}');
            } else if (endpoint.contains('/v1/invoiceitems')) {
                response.setBody('{"id":"ii_test_autochargetool"}');
            } else if (endpoint.contains('/v1/invoices')) {
                response.setBody('{"id":"in_test_autochargetool","status":"draft"}');
            } else {
                response.setStatusCode(404);
                response.setBody('{"error":{"message":"unexpected endpoint in test: ' + endpoint + '"}}');
            }
            return response;
        }
    }

    // ------------------------------------------------------------------ fixtures

    private static Payment_Request__c emiPlan(Merchant__c merchant, String paidSoFar) {
        Payment_Request__c request = PayForceTestDataFactory.request(merchant, AMOUNT);
        update new Payment_Request__c(
            Id = request.Id,
            Payment_Type__c = 'EMI',
            EMI_Principal_Amount__c = AMOUNT,
            EMI_Months__c = 6,
            EMI_Interest_Rate__c = 0,
            EMI_Monthly_Amount__c = 200,
            EMI_Total_Payable__c = AMOUNT,
            EMI_No_Cost__c = true,
            EMI_Instalments_Paid__c = paidSoFar,
            Auto_Pay_EMI__c = true,
            Stripe_Customer_Id__c = CUSTOMER_ID,
            Stripe_Payment_Method_Id__c = PAYMENT_METHOD_ID,
            Next_Auto_Charge_Date__c = Date.today().addDays(20),
            Recipient_Email__c = 'payer@gatewayforce.test.invalid'
        );
        PayForceTestDataFactory.link(request, 'pf_autochargetool_' + request.Id);
        return request;
    }

    private static Recurring_Payment__c recurringPlan(Merchant__c merchant) {
        // Stripe_Subscription_Id__c is unique, and some tests create more than one plan.
        Recurring_Payment__c plan = new Recurring_Payment__c(
            Merchant__c = merchant.Id,
            Frequency__c = 'Monthly',
            Status__c = 'Active',
            Amount__c = 25,
            Currency__c = 'USD',
            Stripe_Subscription_Id__c = SUBSCRIPTION_ID + '_' + merchant.Id,
            Next_Billing_Date__c = Date.today().addMonths(1),
            Recipient_Email__c = 'payer@gatewayforce.test.invalid'
        );
        insert plan;
        return plan;
    }

    // ------------------------------------------------------------------ EMI: listing

    @IsTest
    static void listsOnlyPlansOnASandboxGateway() {
        Merchant__c sandboxMerchant = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(sandboxMerchant, true, 'Stripe');
        emiPlan(sandboxMerchant, '1');

        Merchant__c liveMerchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c liveGateway = PayForceTestDataFactory.gateway(liveMerchant, true, 'Stripe');
        update new Gateway_Connection__c(Id = liveGateway.Id, Environment__c = 'Live');
        emiPlan(liveMerchant, '1');

        Test.startTest();
        List<PayForceAutoChargeTestService.TestableEmiPlan> plans = PayForceAutoChargeTestService.listTestableEmiPlans();
        Test.stopTest();

        Assert.areEqual(1, plans.size(), 'Only the Sandbox merchant\'s plan is offered for testing.');
    }

    @IsTest
    static void listsOnlyActiveRecurringPlansOnASandboxGateway() {
        Merchant__c sandboxMerchant = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(sandboxMerchant, true, 'Stripe');
        recurringPlan(sandboxMerchant);

        Merchant__c liveMerchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c liveGateway = PayForceTestDataFactory.gateway(liveMerchant, true, 'Stripe');
        update new Gateway_Connection__c(Id = liveGateway.Id, Environment__c = 'Live');
        recurringPlan(liveMerchant);

        Test.startTest();
        List<PayForceAutoChargeTestService.TestableRecurringPlan> plans = PayForceAutoChargeTestService.listTestableRecurringPlans();
        Test.stopTest();

        Assert.areEqual(1, plans.size(), 'Only the Sandbox merchant\'s plan is offered for testing.');
    }

    // ------------------------------------------------------------------ EMI: running

    @IsTest
    static void runningTheEmiTestChargesThroughTheRealService() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(merchant, true, 'Stripe');
        Payment_Request__c request = emiPlan(merchant, '1');

        Test.setMock(
            HttpCalloutMock.class,
            new ChargeMock(
                200, '{"id":"pi_test_autochargetool","status":"requires_capture"}',
                200, '{"id":"pi_test_autochargetool","status":"succeeded"}'
            )
        );

        Test.startTest();
        PayForceAutoChargeTestService.TestResult result = PayForceAutoChargeTestService.runEmiTestCharge(request.Id);
        Test.stopTest();

        Assert.isTrue(result.success, 'A Sandbox-gateway plan should be allowed to run: ' + result.message);
        Assert.areEqual(1, [SELECT COUNT() FROM Payment__c WHERE Merchant__c = :merchant.Id],
            'The real PayForceEmiAutoChargeService.chargeDue path recorded the charge.');
    }

    @IsTest
    static void runningTheEmiTestAgainstALiveGatewayIsRefused() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true, 'Stripe');
        update new Gateway_Connection__c(Id = gateway.Id, Environment__c = 'Live');
        Payment_Request__c request = emiPlan(merchant, '1');

        Test.startTest();
        PayForceAutoChargeTestService.TestResult result = PayForceAutoChargeTestService.runEmiTestCharge(request.Id);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isTrue(result.message.contains('Sandbox'), 'The refusal explains why: ' + result.message);
        Assert.areEqual(0, [SELECT COUNT() FROM Payment__c WHERE Merchant__c = :merchant.Id],
            'Nothing should ever be charged against a Live gateway through this tool.');
    }

    @IsTest
    static void runningTheEmiTestOnAPlanWithoutAutoPayIsRefused() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(merchant, true, 'Stripe');
        Payment_Request__c request = emiPlan(merchant, '1');
        update new Payment_Request__c(Id = request.Id, Auto_Pay_EMI__c = false);

        Test.startTest();
        PayForceAutoChargeTestService.TestResult result = PayForceAutoChargeTestService.runEmiTestCharge(request.Id);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isTrue(result.message.contains('Auto Pay EMI'), result.message);
    }

    // ------------------------------------------------------------------ recurring: running

    @IsTest
    static void runningTheRecurringTestChargesTheFullPlanAmount() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(merchant, true, 'Stripe');
        Recurring_Payment__c plan = recurringPlan(merchant);

        Test.setMock(HttpCalloutMock.class, new FullCycleChargeMock());

        Test.startTest();
        PayForceAutoChargeTestService.TestResult result = PayForceAutoChargeTestService.runRecurringTestCharge(plan.Id);
        Test.stopTest();

        Assert.isTrue(result.success, 'A Sandbox-gateway plan should be allowed to run: ' + result.message);
        Assert.isTrue(result.message.contains('999'),
            'The full plan amount, not a proration, should be reported back: ' + result.message);
    }

    @IsTest
    static void runningTheRecurringTestAgainstALiveGatewayIsRefused() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        Gateway_Connection__c gateway = PayForceTestDataFactory.gateway(merchant, true, 'Stripe');
        update new Gateway_Connection__c(Id = gateway.Id, Environment__c = 'Live');
        Recurring_Payment__c plan = recurringPlan(merchant);

        Test.startTest();
        PayForceAutoChargeTestService.TestResult result = PayForceAutoChargeTestService.runRecurringTestCharge(plan.Id);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isTrue(result.message.contains('Sandbox'), result.message);
    }

    @IsTest
    static void runningTheRecurringTestOnAPendingPlanIsRefused() {
        Merchant__c merchant = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.gateway(merchant, true, 'Stripe');
        Recurring_Payment__c plan = recurringPlan(merchant);
        update new Recurring_Payment__c(Id = plan.Id, Status__c = 'Pending Setup');

        Test.startTest();
        PayForceAutoChargeTestService.TestResult result = PayForceAutoChargeTestService.runRecurringTestCharge(plan.Id);
        Test.stopTest();

        Assert.isFalse(result.success);
        Assert.isTrue(result.message.contains('active Stripe subscription'), result.message);
    }
}

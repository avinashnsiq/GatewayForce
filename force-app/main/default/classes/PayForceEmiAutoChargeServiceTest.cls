/**
 * Tests for PayForceEmiAutoChargeService.chargeDue - the once-a-day half of Auto Pay EMI.
 * PayForceCheckoutControllerAutoPayTest covers how a plan gets INTO this state; these tests start
 * from a plan that is already opted in and prove what happens when the day comes to charge it.
 */
@IsTest
private class PayForceEmiAutoChargeServiceTest {

    private static final Decimal AMOUNT = 1200;
    private static final String LINK_TOKEN = 'pf_autocharge_token_4c1d90ab';
    private static final String CUSTOMER_ID = 'cus_test_4c1d90ab';
    private static final String PAYMENT_METHOD_ID = 'pm_test_2f9a64de';
    private static final String INTENT = 'pi_test_autocharge';

    private class Scenario {
        Merchant__c merchant;
        Gateway_Connection__c gateway;
        Payment_Request__c request;
        Payment_Link__c link;
    }

    /** A six-instalment EMI plan, one already paid, opted in to Auto Pay EMI and due today. */
    private static Scenario dueScenario(String paidSoFar) {
        Scenario s = new Scenario();
        s.merchant = PayForceTestDataFactory.merchant();
        s.gateway = PayForceTestDataFactory.gateway(s.merchant, true, 'Stripe');
        s.request = PayForceTestDataFactory.request(s.merchant, AMOUNT);
        update new Payment_Request__c(
            Id = s.request.Id,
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
            Next_Auto_Charge_Date__c = Date.today()
        );
        // Unique per call: this test's chargesSeveralPlansInOneCall builds more than one scenario,
        // and Link_Token__c is unique.
        s.link = PayForceTestDataFactory.link(s.request, LINK_TOKEN + '_' + s.request.Id);
        return s;
    }

    /** Reloads exactly the columns PayForceEmiAutoChargeBatch's query would select. */
    private static Payment_Request__c reload(Id requestId) {
        return [
            SELECT
                Id, Merchant__c, Merchant__r.Default_Currency__c, Related_Record_Id__c,
                EMI_Months__c, EMI_Monthly_Amount__c, EMI_Total_Payable__c, EMI_Instalments_Paid__c,
                Stripe_Customer_Id__c, Stripe_Payment_Method_Id__c
            FROM Payment_Request__c
            WHERE Id = :requestId
        ];
    }

    /** Routes by endpoint: the off-session charge, and PayForceAutoCapture's follow-up capture. */
    private class ChargeMock implements HttpCalloutMock {
        Integer chargeStatusCode;
        String chargeBody;
        Integer captureStatusCode;
        String captureBody;
        Integer chargeCalls = 0;
        Integer captureCalls = 0;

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
                captureCalls++;
                response.setStatusCode(captureStatusCode);
                response.setBody(captureBody);
            } else {
                chargeCalls++;
                response.setStatusCode(chargeStatusCode);
                response.setBody(chargeBody);
            }
            return response;
        }
    }

    private static List<Payment__c> paymentsFor(Id merchantId) {
        return [
            SELECT Status__c, Capture_Type__c, Initiation_Channel__c, Amount__c, Payment_Link__c
            FROM Payment__c
            WHERE Merchant__c = :merchantId
        ];
    }

    // ------------------------------------------------------------------ the happy path

    @IsTest
    static void chargesTheNextUnpaidInstalmentAndAdvancesADate() {
        Scenario s = dueScenario('1');
        Test.setMock(
            HttpCalloutMock.class,
            new ChargeMock(200, '{"id":"' + INTENT + '","status":"requires_capture"}', 200, '{"id":"' + INTENT + '","status":"succeeded"}')
        );

        Test.startTest();
        PayForceEmiAutoChargeService.chargeDue(new List<Payment_Request__c>{ reload(s.request.Id) });
        Test.stopTest();

        List<Payment__c> payments = paymentsFor(s.merchant.Id);
        Assert.areEqual(1, payments.size(), 'One instalment, one payment.');
        Assert.areEqual('Captured', payments[0].Status__c);
        Assert.areEqual('Auto', payments[0].Capture_Type__c);
        Assert.areEqual('EMI Auto-Charge', payments[0].Initiation_Channel__c);
        Assert.areEqual(200.00, payments[0].Amount__c, 'Instalment 2 is the next unpaid one.');
        Assert.areEqual(s.link.Id, payments[0].Payment_Link__c);

        Payment_Request__c after = [
            SELECT Auto_Pay_EMI__c, Next_Auto_Charge_Date__c, EMI_Instalments_Paid__c, Auto_Charge_Error__c
            FROM Payment_Request__c WHERE Id = :s.request.Id
        ];
        Assert.isTrue(after.Auto_Pay_EMI__c, 'Four instalments still remain.');
        Assert.areEqual(Date.today().addMonths(1), after.Next_Auto_Charge_Date__c);
        Assert.isTrue(after.EMI_Instalments_Paid__c.contains('2'), 'PayForceSettlementHandler recorded it settled.');
        Assert.isNull(after.Auto_Charge_Error__c);
    }

    @IsTest
    static void finishingThePlanTurnsAutoPayOffAndMarksTheRequestPaid() {
        Scenario s = dueScenario('1,2,3,4,5');
        Test.setMock(
            HttpCalloutMock.class,
            new ChargeMock(200, '{"id":"' + INTENT + '","status":"requires_capture"}', 200, '{"id":"' + INTENT + '","status":"succeeded"}')
        );

        Test.startTest();
        PayForceEmiAutoChargeService.chargeDue(new List<Payment_Request__c>{ reload(s.request.Id) });
        Test.stopTest();

        Payment_Request__c after = [
            SELECT Auto_Pay_EMI__c, Next_Auto_Charge_Date__c, Status__c FROM Payment_Request__c WHERE Id = :s.request.Id
        ];
        Assert.isFalse(after.Auto_Pay_EMI__c, 'Instalment 6 was the last one.');
        Assert.isNull(after.Next_Auto_Charge_Date__c);
        Assert.areEqual('Paid', after.Status__c);
    }

    @IsTest
    static void aCaptureThatFailsStillLeavesAnAuthorisedPaymentBehind() {
        Scenario s = dueScenario('1');
        Test.setMock(
            HttpCalloutMock.class,
            new ChargeMock(
                200, '{"id":"' + INTENT + '","status":"requires_capture"}',
                402, '{"error":{"code":"card_declined","message":"Declined on capture."}}'
            )
        );

        Test.startTest();
        PayForceEmiAutoChargeService.chargeDue(new List<Payment_Request__c>{ reload(s.request.Id) });
        Test.stopTest();

        List<Payment__c> payments = paymentsFor(s.merchant.Id);
        Assert.areEqual('Authorized', payments[0].Status__c, 'The card authorised; only the capture failed.');
        Assert.areEqual('Manual', payments[0].Capture_Type__c, 'PayForceTransactionController.captureAuthorizedPayment is the fallback.');

        Payment_Request__c after = [SELECT Auto_Pay_EMI__c FROM Payment_Request__c WHERE Id = :s.request.Id];
        Assert.isTrue(after.Auto_Pay_EMI__c, 'The card is fine - a capture-side failure keeps auto-pay running.');
    }

    // ------------------------------------------------------------------ the card says no

    @IsTest
    static void aDeclinedOffSessionChargeTurnsAutoPayOffAndRecordsWhy() {
        Scenario s = dueScenario('1');
        Test.setMock(
            HttpCalloutMock.class,
            new ChargeMock(402, '{"error":{"code":"card_declined","message":"Your card was declined."}}', 200, '{}')
        );

        Test.startTest();
        PayForceEmiAutoChargeService.chargeDue(new List<Payment_Request__c>{ reload(s.request.Id) });
        Test.stopTest();

        Assert.areEqual(0, paymentsFor(s.merchant.Id).size(), 'Nothing was actually charged.');
        Payment_Request__c after = [
            SELECT Auto_Pay_EMI__c, Auto_Charge_Error__c FROM Payment_Request__c WHERE Id = :s.request.Id
        ];
        Assert.isFalse(after.Auto_Pay_EMI__c, 'A card Stripe refuses will refuse again tomorrow.');
        Assert.isTrue(after.Auto_Charge_Error__c.contains('declined'), 'The payer needs to know why to pay by hand.');
    }

    // ------------------------------------------------------------------ our side, not the card's

    @IsTest
    static void noActiveGatewayLeavesAutoPayOnForTomorrow() {
        Scenario s = dueScenario('1');
        // The merchant's only gateway connection is disabled after the plan opted in.
        update new Gateway_Connection__c(Id = s.gateway.Id, Is_Active__c = false, Is_Default__c = false);

        Test.startTest();
        PayForceEmiAutoChargeService.chargeDue(new List<Payment_Request__c>{ reload(s.request.Id) });
        Test.stopTest();

        Payment_Request__c after = [
            SELECT Auto_Pay_EMI__c, Auto_Charge_Error__c FROM Payment_Request__c WHERE Id = :s.request.Id
        ];
        Assert.isTrue(after.Auto_Pay_EMI__c, 'A merchant configuration problem is not the card failing.');
        Assert.isNotNull(after.Auto_Charge_Error__c);
    }

    @IsTest
    static void aPlanWithNoActiveLinkIsLeftOnAndLogged() {
        Scenario s = dueScenario('1');
        update new Payment_Link__c(Id = s.link.Id, Status__c = 'Voided');

        Test.startTest();
        PayForceEmiAutoChargeService.chargeDue(new List<Payment_Request__c>{ reload(s.request.Id) });
        Test.stopTest();

        Payment_Request__c after = [
            SELECT Auto_Pay_EMI__c, Auto_Charge_Error__c FROM Payment_Request__c WHERE Id = :s.request.Id
        ];
        Assert.isTrue(after.Auto_Pay_EMI__c);
        Assert.isTrue(after.Auto_Charge_Error__c.contains('No active payment link'));
    }

    // ------------------------------------------------------------------ the real entry point

    /**
     * PayForceEmiAutoChargeBatch's own query finds the due plan and charges it, end to end -
     * everything else in this class proves chargeDue's behaviour directly, which is what lets this
     * one stay to a single plan: Apex test context allows only one Database.executeBatch call per
     * test method, so this is the batch's wiring being exercised, not chargeDue's logic again.
     */
    @IsTest
    static void theBatchFindsAndChargesADuePlan() {
        dueScenario('1');
        Test.setMock(
            HttpCalloutMock.class,
            new ChargeMock(200, '{"id":"' + INTENT + '","status":"requires_capture"}', 200, '{"id":"' + INTENT + '","status":"succeeded"}')
        );

        Test.startTest();
        Database.executeBatch(new PayForceEmiAutoChargeBatch(), 1);
        Test.stopTest();

        Assert.areEqual(1, [SELECT COUNT() FROM Payment__c], 'The batch\'s own query found the due plan and charged it.');
    }

    @IsTest
    static void anEmptyOrNullListDoesNothing() {
        Test.startTest();
        PayForceEmiAutoChargeService.chargeDue(null);
        PayForceEmiAutoChargeService.chargeDue(new List<Payment_Request__c>());
        Test.stopTest();
        // Reaching this line without a callout or an exception is the assertion.
    }
}

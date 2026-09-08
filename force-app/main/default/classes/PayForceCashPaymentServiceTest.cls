/**
 * Tests for PayForceCashPaymentService.
 *
 * The tests that matter here are the ones about trust. A cash payment is the only Captured payment
 * in GatewayForce with no gateway response behind it, so what is asserted is that it lands in the
 * same vocabulary every other screen reads, that it works precisely where a card cannot, and that
 * it leaves a trail.
 */
@IsTest
private class PayForceCashPaymentServiceTest {

    private static Payment__c onlyPayment() {
        List<Payment__c> found = [
            SELECT Id, Name, Amount__c, Currency__c, Status__c, Capture_Type__c,
                   Payment_Method_Type__c, Initiation_Channel__c, Processed_Date__c,
                   Related_Record_Id__c, Merchant__c, Gateway_Connection__c
            FROM Payment__c
        ];
        Assert.areEqual(1, found.size(), 'Exactly one payment is written per cash collection.');
        return found[0];
    }

    private static Payment_Request__c onlyRequest() {
        List<Payment_Request__c> found = [
            SELECT Id, Amount__c, Status__c, Payment__c, Message__c, Related_Record_Id__c,
                   Due_Date__c, Sent_Date__c
            FROM Payment_Request__c
        ];
        Assert.areEqual(1, found.size(), 'Exactly one request is written per cash collection.');
        return found[0];
    }

    // ------------------------------------------------------------------ the happy path

    @IsTest
    static void cashIsBookedAsACapturedPaymentPaidByCash() {
        PayForceTestDataFactory.merchant();
        Account a = new Account(Name = 'Counter Sale Co');
        insert a;

        Test.startTest();
        PayForceCashPaymentService.CashPayment out =
            PayForceCashPaymentService.recordCashPayment(a.Id, 42.505, 'USD', 'Paid at the counter');
        Test.stopTest();

        Payment__c payment = onlyPayment();
        Assert.areEqual('Captured', payment.Status__c,
            'Cash in hand is captured money, and Captured is what every other screen reads.');
        Assert.areEqual('Cash', payment.Payment_Method_Type__c, 'The whole point of the button.');
        Assert.areEqual('Direct Charge', payment.Initiation_Channel__c, 'No link and no portal was involved.');
        Assert.areEqual('Auto', payment.Capture_Type__c, 'There is no second step to capture notes.');
        Assert.isNotNull(payment.Processed_Date__c, 'The money moved, so it has a moment.');
        Assert.areEqual(42.51, payment.Amount__c, 'Rounded to two places like every other amount.');
        Assert.areEqual(42.51, out.amount, 'And the card is told the figure that was actually booked.');
        Assert.isNotNull(out.paymentName, 'The card shows the payment number the platform assigned.');
    }

    @IsTest
    static void theRequestIsMarkedPaidAndPointsAtThePayment() {
        PayForceTestDataFactory.merchant();
        Account a = new Account(Name = 'Request Pairing Co');
        insert a;

        Test.startTest();
        PayForceCashPaymentService.CashPayment out =
            PayForceCashPaymentService.recordCashPayment(a.Id, 80, 'USD', 'Cash on delivery');
        Test.stopTest();

        Payment_Request__c request = onlyRequest();
        Assert.areEqual('Paid', request.Status__c, 'The ask is settled the moment the cash is taken.');
        Assert.areEqual(out.paymentId, request.Payment__c, 'And it points at the payment that settled it.');
        Assert.areEqual(80, request.Amount__c.intValue(), 'For the amount collected.');
        Assert.areEqual('Cash on delivery', request.Message__c, 'The note reaches the request.');
        Assert.isNotNull(request.Sent_Date__c, 'A settled request is not still sitting in a drawer.');
    }

    @IsTest
    static void bothRecordsPointBackAtTheSourceRecord() {
        PayForceTestDataFactory.merchant();
        Account a = new Account(Name = 'Traceable Co');
        insert a;

        Test.startTest();
        PayForceCashPaymentService.recordCashPayment(a.Id, 25, 'USD', null);
        Test.stopTest();

        // Without both stamps the cash payment exists but never appears in the record page tab that
        // was the reason for taking it there in the first place.
        Assert.areEqual(String.valueOf(a.Id), onlyPayment().Related_Record_Id__c,
            'The payment must name the record it was collected against.');
        Assert.areEqual(String.valueOf(a.Id), onlyRequest().Related_Record_Id__c,
            'And so must the request, which is what the tab actually queries.');
    }

    // ------------------------------------------------------------------ no gateway

    @IsTest
    static void cashIsTakenEvenWithNoGatewayConnectionAtAll() {
        // A merchant that could never take a card. This is the case the whole class exists for:
        // getLinkContext blocks here, and cash must not.
        PayForceTestDataFactory.merchant();
        Account a = new Account(Name = 'No Gateway Co');
        insert a;

        Test.startTest();
        PayForceLinkService.LinkContext ctx = PayForceLinkService.getLinkContext(a.Id);
        PayForceCashPaymentService.CashPayment out =
            PayForceCashPaymentService.recordCashPayment(a.Id, 10, 'USD', null);
        Test.stopTest();

        Assert.isNotNull(ctx.blocker, 'A link is genuinely blocked without a connection.');
        Assert.isNotNull(out.paymentId, 'Cash is not, because no processor has to be reachable.');
        Assert.isNull(onlyPayment().Gateway_Connection__c,
            'And no connection is named, so the payment cannot be mistaken for a card transaction.');
    }

    // ------------------------------------------------------------------ refusals

    @IsTest
    static void aZeroOrNegativeAmountIsRefused() {
        PayForceTestDataFactory.merchant();

        Test.startTest();
        Integer refused = 0;
        for (Decimal bad : new List<Decimal>{ 0, -5, null }) {
            try {
                PayForceCashPaymentService.recordCashPayment(null, bad, 'USD', null);
            } catch (Exception e) {
                refused++;
            }
        }
        Test.stopTest();

        Assert.areEqual(3, refused, 'Nothing at or below zero may be booked as money received.');
        Assert.isTrue([SELECT COUNT() FROM Payment__c] == 0, 'And nothing is written when it is refused.');
    }

    @IsTest
    static void withNoMerchantThereIsNothingToBookAgainst() {
        Test.startTest();
        Boolean refused = false;
        try {
            PayForceCashPaymentService.recordCashPayment(null, 10, 'USD', null);
        } catch (Exception e) {
            refused = true;
        }
        Test.stopTest();

        Assert.isTrue(refused, 'A payment with no merchant belongs to nobody.');
    }

    // ------------------------------------------------------------------ currency

    @IsTest
    static void anUnsupportedCurrencyFallsBackRatherThanLosingThePayment() {
        PayForceTestDataFactory.merchant();

        Test.startTest();
        PayForceCashPaymentService.CashPayment out =
            PayForceCashPaymentService.recordCashPayment(null, 15, 'ZZZ', null);
        Test.stopTest();

        // Currency__c is restricted, so an unknown code would reject the insert. Losing a display
        // detail is a far smaller failure than losing the record that money came in.
        Assert.isNotNull(out.paymentId, 'A bad currency code must not cost us the payment.');
        Assert.areEqual('USD', onlyPayment().Currency__c, 'It falls back to the service default.');
    }

    @IsTest
    static void aBlankCurrencyFallsBackToTheDefault() {
        PayForceTestDataFactory.merchant();

        Test.startTest();
        PayForceCashPaymentService.recordCashPayment(null, 15, null, null);
        Test.stopTest();

        Assert.areEqual('USD', onlyPayment().Currency__c, 'An amount without a currency is not a figure.');
    }

    // ------------------------------------------------------------------ audit

    @IsTest
    static void everyCashPaymentLeavesAnAuditRow() {
        PayForceTestDataFactory.merchant();
        Account a = new Account(Name = 'Audited Co');
        insert a;

        Test.startTest();
        PayForceCashPaymentService.CashPayment out =
            PayForceCashPaymentService.recordCashPayment(a.Id, 99, 'USD', null);
        Test.stopTest();

        List<Audit_Log__c> logs = [
            SELECT Event_Type__c, Affected_Record__c, Affected_Object__c, Detail__c
            FROM Audit_Log__c
            WHERE Affected_Record__c = :String.valueOf(out.paymentId)
        ];
        // This is the only Captured payment in the system written on a person's word, with no
        // gateway response to check it against. Who recorded it is the only trail there is.
        Assert.areEqual(1, logs.size(), 'A cash payment must always be auditable.');
        Assert.areEqual('Payment Processed', logs[0].Event_Type__c, 'It is a payment event.');
        Assert.areEqual('Payment__c', logs[0].Affected_Object__c, 'Against the payment.');
        Assert.isTrue(logs[0].Detail__c.contains('No gateway'),
            'The detail has to say no processor was involved: ' + logs[0].Detail__c);
    }

    // ------------------------------------------------------------------ the record page

    @IsTest
    static void aCashPaymentShowsUpInTheRecordPageTab() {
        PayForceTestDataFactory.merchant();
        Account a = new Account(Name = 'Visible Co');
        insert a;

        Test.startTest();
        PayForceCashPaymentService.recordCashPayment(a.Id, 60, 'USD', 'Counter');
        List<PayForceLinkService.RelatedRequest> rows = PayForceLinkService.getRelatedRequests(a.Id);
        Test.stopTest();

        // The two halves have to agree: the tab reads requests and their payment, and a cash
        // payment that did not appear there would be money the record page never admits to.
        Assert.areEqual(1, rows.size(), 'The cash collection belongs in the record page list.');
        Assert.areEqual('Captured', rows[0].paymentStatus, 'Reported as captured money.');
        Assert.areEqual('Cash', rows[0].methodType, 'And as cash.');
        Assert.areEqual(60, rows[0].amount.intValue(), 'For what was collected.');
    }
}
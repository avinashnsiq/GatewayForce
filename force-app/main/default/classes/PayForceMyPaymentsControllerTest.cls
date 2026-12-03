/**
 * Tests for PayForceMyPaymentsController.getMyEmiPlans.
 *
 * WHAT THESE ARE REALLY ABOUT
 *   Scoping. Every row this method returns is money somebody owes, and the whole class exists to
 *   answer "whose". A plan raised for another address must not appear, and the assertion that it
 *   does not is the first test here rather than an afterthought - a leak in this direction shows
 *   one customer another customer's debt.
 *
 *   The instalment figures themselves are PayForceEmiCalculator's, tested there. What is checked
 *   here is that this page reads the same schedule the checkout does, so the two cannot disagree
 *   about what is still owed.
 */
@IsTest
private class PayForceMyPaymentsControllerTest {

    private static final String MINE = 'mine@example.com';
    private static final String SOMEBODY_ELSE = 'not.mine@example.com';

    /**
     * One EMI request, addressed to whoever is asked for, with a live link on it.
     *
     * Runs as the admin, so sharing is not in the way of setting the fixture up - the scoping under
     * test is the email match, which is what the running user's address decides.
     */
    private static Payment_Request__c emiRequestFor(
        Merchant__c merchant, String email, Integer months, Decimal monthly, Decimal total, String paid
    ) {
        Payment_Request__c request = PayForceTestDataFactory.request(merchant, total);
        update new Payment_Request__c(
            Id = request.Id,
            Recipient_Email__c = email,
            Payment_Type__c = 'EMI',
            EMI_Months__c = months,
            EMI_Monthly_Amount__c = monthly,
            EMI_Total_Payable__c = total,
            EMI_Principal_Amount__c = total,
            EMI_No_Cost__c = true,
            EMI_Interest_Rate__c = 0,
            EMI_Instalments_Paid__c = paid
        );
        Payment_Link__c link = PayForceTestDataFactory.link(request, 'tok_' + email + '_' + months);
        update new Payment_Link__c(Id = link.Id, Max_Allowed_Uses__c = months, Use_Count__c = 0);
        return request;
    }

    /** A user whose email is the address the fixtures are addressed to. */
    private static User payer(String email) {
        return new User(
            Id = UserInfo.getUserId(),
            Email = email
        );
    }

    @IsTest
    static void aPlanRaisedForSomebodyElseIsNotReturned() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        emiRequestFor(m, SOMEBODY_ELSE, 3, 100, 300, null);
        update payer(MINE);

        Test.startTest();
        List<PayForceMyPaymentsController.MyEmiPlanRow> plans = PayForceMyPaymentsController.getMyEmiPlans();
        Test.stopTest();

        Assert.areEqual(0, plans.size(), 'Somebody else being sent a plan is not this payer seeing one.');
    }

    /**
     * A LIKE against a joined address list can match a fragment of a longer address - the reason
     * the method splits and compares the whole entry rather than trusting the query.
     */
    @IsTest
    static void anAddressThatMerelyContainsThePayersIsNotAMatch() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        emiRequestFor(m, 'not-' + MINE, 3, 100, 300, null);
        update payer(MINE);

        Test.startTest();
        List<PayForceMyPaymentsController.MyEmiPlanRow> plans = PayForceMyPaymentsController.getMyEmiPlans();
        Test.stopTest();

        Assert.areEqual(0, plans.size(), 'not-mine@example.com contains mine@example.com and is not it.');
    }

    @IsTest
    static void aPlanReportsEveryInstalmentAndWhichAreSettled() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        emiRequestFor(m, MINE, 3, 100, 300, '1');
        update payer(MINE);

        Test.startTest();
        List<PayForceMyPaymentsController.MyEmiPlanRow> plans = PayForceMyPaymentsController.getMyEmiPlans();
        Test.stopTest();

        Assert.areEqual(1, plans.size());
        PayForceMyPaymentsController.MyEmiPlanRow plan = plans[0];
        Assert.areEqual(3, plan.months);
        Assert.areEqual(3, plan.instalments.size());
        Assert.isTrue(plan.instalments[0].paid, 'Instalment 1 is settled.');
        Assert.isFalse(plan.instalments[1].paid);
        Assert.isFalse(plan.instalments[2].paid);
        Assert.areEqual(200.00, plan.amountDue, 'Two of three still owed, at 100 each.');
        Assert.isTrue(plan.payable, 'The link is open and something is owed, so the Pay button has somewhere to go.');
        Assert.isNotNull(plan.linkToken);
    }

    @IsTest
    static void aFullySettledPlanIsListedButNotPayable() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        emiRequestFor(m, MINE, 3, 100, 300, '1,2,3');
        update payer(MINE);

        Test.startTest();
        List<PayForceMyPaymentsController.MyEmiPlanRow> plans = PayForceMyPaymentsController.getMyEmiPlans();
        Test.stopTest();

        Assert.areEqual(1, plans.size(), 'A paid-off plan is still the record of having paid it.');
        Assert.areEqual(0, plans[0].amountDue);
        Assert.isFalse(plans[0].payable, 'Nothing left to pay, so nothing to press.');
    }

    /**
     * Money owed and no way to pay it. The plan still shows - what is owed does not stop being owed
     * because the link went stale - but without a button that would only lead to a refusal.
     */
    @IsTest
    static void aSpentLinkLeavesThePlanVisibleAndUnpayable() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Payment_Request__c request = emiRequestFor(m, MINE, 3, 100, 300, '1');
        Payment_Link__c link = [SELECT Id FROM Payment_Link__c WHERE Payment_Request__c = :request.Id LIMIT 1];
        update new Payment_Link__c(Id = link.Id, Status__c = 'Voided');
        update payer(MINE);

        Test.startTest();
        List<PayForceMyPaymentsController.MyEmiPlanRow> plans = PayForceMyPaymentsController.getMyEmiPlans();
        Test.stopTest();

        Assert.areEqual(1, plans.size());
        Assert.areEqual(200.00, plans[0].amountDue, 'Still owed.');
        Assert.isFalse(plans[0].payable);
        Assert.isNull(plans[0].linkToken, 'No token, so the page cannot offer a checkout that would refuse them.');
    }

    /** An ordinary payment request is not a plan and must not appear on this tab. */
    @IsTest
    static void aRequestWithNoPlanIsNotListed() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Payment_Request__c request = PayForceTestDataFactory.request(m, 500);
        update new Payment_Request__c(Id = request.Id, Recipient_Email__c = MINE);
        update payer(MINE);

        Test.startTest();
        List<PayForceMyPaymentsController.MyEmiPlanRow> plans = PayForceMyPaymentsController.getMyEmiPlans();
        Test.stopTest();

        Assert.areEqual(0, plans.size(), 'EMI_Months__c is what makes a request a plan.');
    }

    // ------------------------------------------------------------------ getMyPendingPayments (QA BUG-058)

    @IsTest
    static void anUnpaidLinkSentToMeIsListedWithItsToken() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Payment_Request__c request = requestFor(m, MINE, 125);
        PayForceTestDataFactory.link(request, 'tok_pending_1');
        update payer(MINE);

        Test.startTest();
        List<PayForceMyPaymentsController.MyPendingRow> rows = PayForceMyPaymentsController.getMyPendingPayments();
        Test.stopTest();

        Assert.areEqual(1, rows.size(), 'An opened-then-abandoned link must still be there when the payer returns.');
        Assert.areEqual(request.Id, rows[0].requestId);
        Assert.areEqual(125, rows[0].amount);
        Assert.areEqual('tok_pending_1', rows[0].linkToken, 'Pay now needs the token.');
    }

    @IsTest
    static void anUnpaidLinkSentToSomebodyElseIsNotListed() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.link(requestFor(m, SOMEBODY_ELSE, 125), 'tok_pending_2');
        PayForceTestDataFactory.link(requestFor(m, 'not-' + MINE, 125), 'tok_pending_3');
        update payer(MINE);

        Test.startTest();
        List<PayForceMyPaymentsController.MyPendingRow> rows = PayForceMyPaymentsController.getMyPendingPayments();
        Test.stopTest();

        Assert.areEqual(0, rows.size(), 'Neither another address nor one that merely contains mine is mine.');
    }

    @IsTest
    static void aRequestThatHasBeenPaidIsNotListed() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Payment__c payment = PayForceTestDataFactory.capturedPayment(m, null, 80);
        Payment_Request__c request = requestFor(m, MINE, 80);
        PayForceTestDataFactory.link(request, 'tok_pending_4');
        update new Payment_Request__c(Id = request.Id, Payment__c = payment.Id, Status__c = 'Paid');
        update payer(MINE);

        Test.startTest();
        List<PayForceMyPaymentsController.MyPendingRow> rows = PayForceMyPaymentsController.getMyPendingPayments();
        Test.stopTest();

        Assert.areEqual(0, rows.size());
    }

    /** An attempt is a Payment__c and already shows under its own status, so it must not show twice. */
    @IsTest
    static void aRequestWithAnAttemptAgainstItsLinkIsNotListedAgain() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Payment_Request__c request = requestFor(m, MINE, 60);
        Payment_Link__c link = PayForceTestDataFactory.link(request, 'tok_pending_5');
        Payment__c attempt = PayForceTestDataFactory.payment(m, null, 60, 'Pending');
        update new Payment__c(Id = attempt.Id, Payment_Link__c = link.Id);
        update payer(MINE);

        Test.startTest();
        List<PayForceMyPaymentsController.MyPendingRow> rows = PayForceMyPaymentsController.getMyPendingPayments();
        Test.stopTest();

        Assert.areEqual(0, rows.size());
    }

    @IsTest
    static void aLinkThatNoLongerWorksIsNotOfferedForPayment() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Payment_Link__c voided = PayForceTestDataFactory.link(requestFor(m, MINE, 10), 'tok_pending_6');
        update new Payment_Link__c(Id = voided.Id, Status__c = 'Voided');
        Payment_Link__c expired = PayForceTestDataFactory.link(requestFor(m, MINE, 20), 'tok_pending_7');
        update new Payment_Link__c(Id = expired.Id, Expiry_Date__c = System.now().addDays(-1));
        update payer(MINE);

        Test.startTest();
        List<PayForceMyPaymentsController.MyPendingRow> rows = PayForceMyPaymentsController.getMyPendingPayments();
        Test.stopTest();

        Assert.areEqual(0, rows.size(), 'A Pay now that leads to a refusal is worse than no button.');
    }

    @IsTest
    static void anInstalmentPlanIsLeftToItsOwnSection() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        emiRequestFor(m, MINE, 3, 100, 300, null);
        update payer(MINE);

        Test.startTest();
        List<PayForceMyPaymentsController.MyPendingRow> rows = PayForceMyPaymentsController.getMyPendingPayments();
        Test.stopTest();

        Assert.areEqual(0, rows.size(), 'Plans are listed under Instalments, not as a one-off request.');
    }

    // ------------------------------------------------------------------ getRecentActivity (the bell)

    /** An ordinary (non-EMI) request addressed to whoever is asked for, with a live link on it. */
    private static Payment_Request__c requestFor(Merchant__c merchant, String email, Decimal amount) {
        Payment_Request__c request = PayForceTestDataFactory.request(merchant, amount);
        update new Payment_Request__c(Id = request.Id, Recipient_Email__c = email);
        return request;
    }

    @IsTest
    static void aLinkRaisedSinceTheCutoffIsReported() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Payment_Request__c request = requestFor(m, MINE, 250);
        PayForceTestDataFactory.link(request, 'tok_activity_link_1');
        update payer(MINE);

        Test.startTest();
        List<PayForceMyPaymentsController.ActivityItem> activity =
            PayForceMyPaymentsController.getRecentActivity(System.now().addMinutes(-5));
        Test.stopTest();

        Assert.areEqual(1, activity.size());
        Assert.areEqual('Link', activity[0].kind);
        Assert.areEqual(250, activity[0].amount);
        Assert.isNotNull(activity[0].linkToken);
    }

    @IsTest
    static void aLinkRaisedForSomebodyElseIsNotReported() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Payment_Request__c request = requestFor(m, SOMEBODY_ELSE, 250);
        PayForceTestDataFactory.link(request, 'tok_activity_link_2');
        update payer(MINE);

        Test.startTest();
        List<PayForceMyPaymentsController.ActivityItem> activity =
            PayForceMyPaymentsController.getRecentActivity(System.now().addMinutes(-5));
        Test.stopTest();

        Assert.areEqual(0, activity.size());
    }

    @IsTest
    static void aLinkRaisedBeforeTheCutoffIsNotReported() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Payment_Request__c request = requestFor(m, MINE, 250);
        PayForceTestDataFactory.link(request, 'tok_activity_link_3');
        update payer(MINE);

        Test.startTest();
        // The link was just created, so "since a minute from now" must exclude it.
        List<PayForceMyPaymentsController.ActivityItem> activity =
            PayForceMyPaymentsController.getRecentActivity(System.now().addMinutes(1));
        Test.stopTest();

        Assert.areEqual(0, activity.size(), 'Already seen, so it must not be reported again.');
    }

    @IsTest
    static void aCapturedPaymentOfMineIsReported() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Payment__c payment = PayForceTestDataFactory.capturedPayment(m, null, 99.50);
        Payment_Request__c request = requestFor(m, MINE, 99.50);
        update new Payment_Request__c(Id = request.Id, Payment__c = payment.Id);
        update payer(MINE);

        Test.startTest();
        List<PayForceMyPaymentsController.ActivityItem> activity =
            PayForceMyPaymentsController.getRecentActivity(System.now().addMinutes(-5));
        Test.stopTest();

        Assert.areEqual(1, activity.size());
        Assert.areEqual('Payment', activity[0].kind);
        Assert.areEqual(payment.Id, activity[0].paymentId);
        Assert.areEqual(99.50, activity[0].amount);
    }

    @IsTest
    static void anAuthorizedPaymentIsNotYetReportedAsComplete() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Payment__c payment = PayForceTestDataFactory.payment(m, null, 60, 'Authorized');
        Payment_Request__c request = requestFor(m, MINE, 60);
        update new Payment_Request__c(Id = request.Id, Payment__c = payment.Id);
        update payer(MINE);

        Test.startTest();
        List<PayForceMyPaymentsController.ActivityItem> activity =
            PayForceMyPaymentsController.getRecentActivity(System.now().addMinutes(-5));
        Test.stopTest();

        Assert.areEqual(0, activity.size(), 'Only Captured counts as complete.');
    }

    @IsTest
    static void linksAndPaymentsComeBackNewestFirst() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        Payment__c payment = PayForceTestDataFactory.capturedPayment(m, null, 40);
        Payment_Request__c paid = requestFor(m, MINE, 40);
        update new Payment_Request__c(Id = paid.Id, Payment__c = payment.Id);

        Payment_Request__c linked = requestFor(m, MINE, 70);
        PayForceTestDataFactory.link(linked, 'tok_activity_order');
        update payer(MINE);

        Test.startTest();
        List<PayForceMyPaymentsController.ActivityItem> activity =
            PayForceMyPaymentsController.getRecentActivity(System.now().addMinutes(-5));
        Test.stopTest();

        Assert.areEqual(2, activity.size());
        Assert.isTrue(
            activity[0].occurredOn >= activity[1].occurredOn,
            'Newest activity leads, so the bell does not bury what just happened.'
        );
    }

    @IsTest
    static void withNoSinceGivenTheDefaultLookbackStillScopesToTheCaller() {
        Merchant__c m = PayForceTestDataFactory.merchant();
        PayForceTestDataFactory.link(requestFor(m, SOMEBODY_ELSE, 250), 'tok_activity_noemail');
        update payer(MINE);

        Test.startTest();
        // A null since falls back to a 30-day lookback rather than throwing - proven here by a
        // payer with nothing of their own still getting a clean empty list, not an error.
        List<PayForceMyPaymentsController.ActivityItem> activity =
            PayForceMyPaymentsController.getRecentActivity(null);
        Test.stopTest();

        Assert.isNotNull(activity);
        Assert.areEqual(0, activity.size());
    }
}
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
}

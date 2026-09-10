/**
 * Tests for PayForceEmiCalculator.
 *
 * The worked examples here are the contract the EMI modal's own JavaScript preview is held to: it
 * computes the same plan client-side so an adviser can see the figures before raising the link, and
 * these are the numbers both copies have to produce. Change one and this suite says so.
 */
@IsTest
private class PayForceEmiCalculatorTest {

    /**
     * The invariant everything else rests on: the instalments add up to the total, exactly, with no
     * cent gained or lost to rounding. Asserted across every tenure and both kinds of plan rather
     * than on one example, because rounding drift is precisely the thing that hides in the cases
     * nobody checked.
     */
    @IsTest
    static void theInstalmentsAlwaysSumToTheTotalExactly() {
        for (Integer months : PayForceEmiCalculator.TENURES) {
            for (Decimal principal : new List<Decimal>{ 1, 999.99, 1000, 200000, 12345.67 }) {
                for (Decimal rate : new List<Decimal>{ 0, 7.5, 14, 99.99 }) {
                    PayForceEmiCalculator.Plan plan = PayForceEmiCalculator.quote(principal, months, rate, false);
                    Decimal summed = (plan.monthlyAmount * (months - 1)) + plan.finalAmount;
                    Assert.areEqual(
                        plan.totalPayable, summed,
                        principal + ' over ' + months + ' months at ' + rate + '% summed to ' + summed
                    );
                }
                PayForceEmiCalculator.Plan free = PayForceEmiCalculator.quote(principal, months, null, true);
                Assert.areEqual(
                    free.totalPayable, (free.monthlyAmount * (months - 1)) + free.finalAmount,
                    'No-Cost ' + principal + ' over ' + months + ' months did not sum back'
                );
            }
        }
    }

    // ------------------------------------------------------------------ no cost

    @IsTest
    static void aNoCostPlanSplitsThePrincipalAndChargesNothing() {
        PayForceEmiCalculator.Plan plan = PayForceEmiCalculator.quote(200000, 6, null, true);

        Assert.isTrue(plan.noCost);
        Assert.areEqual(0, plan.annualInterestRate, 'No-Cost is quoted at zero however the rate arrived.');
        Assert.areEqual(200000.00, plan.totalPayable, 'The payer repays the principal and nothing more.');
        Assert.areEqual(0, plan.totalInterest);
        Assert.areEqual(33333.33, plan.monthlyAmount);
        Assert.areEqual(33333.35, plan.finalAmount, 'The two cents of drift are owed in the last month, not lost.');
    }

    /** A rate supplied alongside No-Cost is discarded, not applied - the flag is the instruction. */
    @IsTest
    static void aNoCostPlanIgnoresAnyRateSentWithIt() {
        PayForceEmiCalculator.Plan plan = PayForceEmiCalculator.quote(1000, 3, 25, true);

        Assert.areEqual(0, plan.annualInterestRate);
        Assert.areEqual(1000.00, plan.totalPayable);
        Assert.areEqual(333.33, plan.monthlyAmount);
        Assert.areEqual(333.34, plan.finalAmount);
    }

    /**
     * A zero rate is the same plan as No-Cost, reached by the other route. It matters because the
     * formula divides by (1+r)^n - 1, which is zero when r is - see the class header.
     */
    @IsTest
    static void aZeroRateIsTheSamePlanAsNoCostAndDoesNotDivideByZero() {
        PayForceEmiCalculator.Plan zero = PayForceEmiCalculator.quote(1000, 3, 0, false);
        PayForceEmiCalculator.Plan free = PayForceEmiCalculator.quote(1000, 3, null, true);

        Assert.areEqual(free.totalPayable, zero.totalPayable);
        Assert.areEqual(free.monthlyAmount, zero.monthlyAmount);
        Assert.areEqual(free.finalAmount, zero.finalAmount);
        Assert.isFalse(zero.noCost, 'Same arithmetic, different statement: nobody called this No-Cost.');
    }

    // ------------------------------------------------------------------ interest bearing

    @IsTest
    static void interestIsAmortisedAtATwelfthOfTheAnnualRate() {
        PayForceEmiCalculator.Plan plan = PayForceEmiCalculator.quote(200000, 12, 14, false);

        Assert.isFalse(plan.noCost);
        Assert.areEqual(14.00, plan.annualInterestRate);
        Assert.areEqual(215489.08, plan.totalPayable);
        Assert.areEqual(15489.08, plan.totalInterest);
        Assert.areEqual(17957.42, plan.monthlyAmount);
        Assert.areEqual(17957.46, plan.finalAmount);
    }

    @IsTest
    static void aSmallPrincipalOverASixMonthTenure() {
        PayForceEmiCalculator.Plan plan = PayForceEmiCalculator.quote(1200, 6, 12, false);

        Assert.areEqual(1242.35, plan.totalPayable);
        Assert.areEqual(42.35, plan.totalInterest);
        Assert.areEqual(207.05, plan.monthlyAmount);
        Assert.areEqual(207.10, plan.finalAmount);
    }

    @IsTest
    static void theLongestTenureCostsTheMostInterest() {
        PayForceEmiCalculator.Plan shortPlan = PayForceEmiCalculator.quote(5000, 3, 9.5, false);
        PayForceEmiCalculator.Plan longPlan = PayForceEmiCalculator.quote(5000, 24, 9.5, false);

        Assert.isTrue(longPlan.totalInterest > shortPlan.totalInterest,
            'Borrowing the same sum for longer must cost more, not less.');
        Assert.isTrue(longPlan.monthlyAmount < shortPlan.monthlyAmount,
            'And each instalment must be smaller, which is the whole point of the longer tenure.');
        Assert.areEqual(5509.74, longPlan.totalPayable);
    }

    // ------------------------------------------------------------------ refusals

    @IsTest
    static void anAmountOfZeroOrLessIsRefused() {
        for (Decimal bad : new List<Decimal>{ null, 0, -1 }) {
            try {
                PayForceEmiCalculator.quote(bad, 6, 10, false);
                Assert.fail('Expected a refusal for an amount of ' + bad);
            } catch (AuraHandledException e) {
                Assert.isTrue(e.getMessage().contains('greater than zero'), e.getMessage());
            }
        }
    }

    @IsTest
    static void aTenureNotOnOfferIsRefused() {
        for (Integer bad : new List<Integer>{ null, 0, 1, 7, 36, -6 }) {
            try {
                PayForceEmiCalculator.quote(1000, bad, 10, false);
                Assert.fail('Expected a refusal for a tenure of ' + bad);
            } catch (AuraHandledException e) {
                Assert.isTrue(e.getMessage().contains('how many months'), e.getMessage());
            }
        }
    }

    /**
     * A missing or absurd rate is refused rather than quoted. The ceiling is a typo guard, not a
     * regulatory one - see MAX_ANNUAL_RATE - and the likeliest typo it catches is a monthly rate
     * typed into a field that means an annual one.
     */
    @IsTest
    static void aMissingOrAbsurdRateIsRefusedUnlessTheP1anIsNoCost() {
        for (Decimal bad : new List<Decimal>{ null, -0.01, 100.01, 1200 }) {
            try {
                PayForceEmiCalculator.quote(1000, 6, bad, false);
                Assert.fail('Expected a refusal for an annual rate of ' + bad);
            } catch (AuraHandledException e) {
                Assert.isTrue(e.getMessage().contains('interest rate'), e.getMessage());
            }
        }
        // The same missing rate is fine when the plan says no interest is being charged at all.
        Assert.areEqual(0, PayForceEmiCalculator.quote(1000, 6, null, true).annualInterestRate);
    }

    @IsTest
    static void theTenuresOnOfferAreTheOnesAccepted() {
        for (Integer months : PayForceEmiCalculator.TENURES) {
            Assert.areEqual(months, PayForceEmiCalculator.quote(1000, months, 10, false).months);
        }
    }
}

/**
 * PayForceEmiCalculator
 * ---------------------
 * Turns a principal, a tenure and an interest rate into the instalment figures a payer is quoted.
 *
 * WHY THIS IS ITS OWN CLASS
 *   Two callers need the same arithmetic to agree exactly: PayForceLinkService, which stamps the
 *   quoted figures onto the Payment_Request__c when the link is raised, and the EMI modal, which
 *   shows the payer's adviser what those figures will be before they raise it. The modal's copy is
 *   JavaScript and unavoidably separate, so the numbers are defined once here, in the copy that is
 *   stored and therefore authoritative, and the modal's preview is checked against it by
 *   PayForceEmiCalculatorTest's worked examples rather than by hope.
 *
 * THE RATE IS ANNUAL
 *   14 means 14% a year, which is how a lender quotes one and how a payer reads one. The monthly
 *   rate the formula actually uses is a twelfth of it. Nothing in this class takes a monthly rate:
 *   accepting both would make every stored EMI_Interest_Rate__c ambiguous after the fact.
 *
 * WHAT "NO COST" MEANS HERE
 *   The principal divided by the months, and no interest at all - not interest absorbed by a
 *   merchant discount, which is what a retailer usually means by the phrase and which would need a
 *   discount to exist somewhere in this data model. Total payable therefore equals the principal.
 *
 * ROUNDING, AND WHY THE LAST INSTALMENT IS ITS OWN NUMBER
 *   A monthly figure has to be a payable amount, so it is rounded to two decimal places - and 12
 *   rounded instalments almost never add up to the total. Rather than let the plan quietly collect
 *   or lose a few cents, the rounding drift is put where it can be seen and paid: the final
 *   instalment carries it. finalAmount is what the payer owes in the last month, monthlyAmount is
 *   what they owe in every other month, and the two together always sum to totalPayable exactly.
 *   The assertion that they do is the first test in the suite.
 */
public with sharing class PayForceEmiCalculator {

    /** Tenures the modal offers, and the only ones accepted here. See TENURES on why it is closed. */
    public static final List<Integer> TENURES = new List<Integer>{ 3, 6, 9, 12, 18, 24 };

    private static final Set<Integer> ALLOWED_TENURES = new Set<Integer>(TENURES);

    /**
     * An annual rate above this is refused as a typo rather than quoted.
     *
     * Not a regulatory limit and not pretending to be one - it is the point past which a number is
     * far likelier to be a slip (a monthly rate typed into an annual field, a stray digit) than a
     * genuine quote, and a mistake here is stamped onto a payer's plan and emailed.
     */
    private static final Decimal MAX_ANNUAL_RATE = 100;

    private static final String BAD_AMOUNT_MESSAGE = 'Enter an amount greater than zero.';
    private static final String BAD_MONTHS_MESSAGE = 'Choose how many months the payer has to repay.';
    private static final String BAD_RATE_MESSAGE =
        'Enter an annual interest rate between 0 and ' + MAX_ANNUAL_RATE + '%, or choose No-Cost EMI.';

    /** One quoted plan. Every figure here is what the payer is told, and what gets stored. */
    public class Plan {
        @AuraEnabled public Decimal principal;
        @AuraEnabled public Integer months;
        /** Annual, in percent. Zero for a No-Cost EMI. */
        @AuraEnabled public Decimal annualInterestRate;
        @AuraEnabled public Boolean noCost;
        /** Payable in every month but the last. */
        @AuraEnabled public Decimal monthlyAmount;
        /** The last month, carrying the rounding drift - see the class header. */
        @AuraEnabled public Decimal finalAmount;
        @AuraEnabled public Decimal totalPayable;
        /** totalPayable - principal. Zero for a No-Cost EMI. */
        @AuraEnabled public Decimal totalInterest;
    }

    /**
     * @param principal   what is owed today - Payment_Request__c.Amount__c.
     * @param months      one of TENURES.
     * @param annualRate  annual interest, in percent. Ignored when noCost is true.
     * @param noCost      true to split the principal evenly and charge no interest.
     *
     * Throws AuraHandledException on anything it will not quote, so the modal reports the same
     * refusal the server would rather than raising a link the payer cannot be held to.
     */
    public static Plan quote(Decimal principal, Integer months, Decimal annualRate, Boolean noCost) {
        if (principal == null || principal <= 0) {
            throw userError(BAD_AMOUNT_MESSAGE);
        }
        if (months == null || !ALLOWED_TENURES.contains(months)) {
            throw userError(BAD_MONTHS_MESSAGE);
        }
        Boolean free = (noCost == true);
        Decimal rate = free ? 0 : annualRate;
        if (!free && (rate == null || rate < 0 || rate > MAX_ANNUAL_RATE)) {
            throw userError(BAD_RATE_MESSAGE);
        }

        Decimal owed = principal.setScale(2, System.RoundingMode.HALF_UP);

        Plan plan = new Plan();
        plan.principal = owed;
        plan.months = months;
        plan.annualInterestRate = rate.setScale(2, System.RoundingMode.HALF_UP);
        plan.noCost = free;

        /*
         * A zero rate is not a special case of the formula - it is a division by zero in it, since
         * the denominator (1+r)^n - 1 collapses to zero. Handled as the plain split it actually is,
         * which is also exactly what No-Cost means, so both reach the same branch.
         */
        Decimal total = (rate == 0)
            ? owed
            : (monthlyInstalmentAt(owed, months, rate) * months).setScale(2, System.RoundingMode.HALF_UP);

        plan.totalPayable = total;
        plan.totalInterest = (total - owed).setScale(2, System.RoundingMode.HALF_UP);
        plan.monthlyAmount = (total / months).setScale(2, System.RoundingMode.DOWN);
        // Rounded DOWN above, so the drift is always owed rather than overpaid, and always lands here.
        plan.finalAmount = (total - (plan.monthlyAmount * (months - 1))).setScale(2, System.RoundingMode.HALF_UP);
        return plan;
    }

    /**
     * The standard amortising instalment: P x r x (1+r)^n / ((1+r)^n - 1), r monthly.
     *
     * Computed in Double rather than Decimal because Math.pow takes and returns Double, and a
     * fractional exponent has no exact Decimal answer anyway. The result is immediately brought
     * back to Decimal and rounded by the caller, so nothing downstream inherits binary floating
     * point - only this one intermediate does.
     */
    private static Decimal monthlyInstalmentAt(Decimal principal, Integer months, Decimal annualRate) {
        Double r = (annualRate / 12 / 100).doubleValue();
        Double growth = Math.pow(1 + r, months);
        Double instalment = principal.doubleValue() * r * growth / (growth - 1);
        return Decimal.valueOf(instalment);
    }

    /** Same pattern as PayForceRecurringPaymentService.userError - see its header. */
    private static AuraHandledException userError(String message) {
        AuraHandledException ex = new AuraHandledException(message);
        ex.setMessage(message);
        return ex;
    }
}

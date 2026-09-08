/**
 * PayForceIssueController
 * -----------------------
 * The LWC-facing door onto the Raise Issue flow. Every method here is a thin adapter over
 * PayForceIssueService: validate nothing twice, decide nothing, just translate between what a
 * Lightning component can send and receive and what the service speaks.
 *
 * PUBLIC SURFACE
 *   raiseIssue(paymentId, issueType, priority, description, contactEmail) -> IssueRow
 *   getIssuesForPayment(paymentId)                                       -> List<IssueRow>
 *   resolveIssue(caseId, resolutionNote)                                 -> IssueRow
 *
 * WHY THE LOGIC IS NOT IN HERE
 *   PayForceIssueService owns the rules - the five legal issue types, the priority mapping, the
 *   Origin resolution, the savepoint that keeps the Case and its link together, the audit row and the
 *   notification. That leaves the service callable from a trigger, a queueable or a Flow without
 *   dragging AuraHandledException into a context that has no UI to show it, and it leaves exactly one
 *   place to change when a rule changes. This class exists to satisfy UNIVERSAL RULES 4, 5 and 6, and
 *   for nothing else.
 *
 * CACHEABILITY (UNIVERSAL RULE 4)
 *   getIssuesForPayment reads for a list view and is `cacheable=true`. raiseIssue and resolveIssue
 *   both write, so neither is - marking a writer cacheable makes the platform refuse the DML at
 *   runtime, which is a bug that only shows up in the browser.
 *
 * ERROR HANDLING (UNIVERSAL RULE 5)
 *   Three layers, in this order, in every method:
 *     1. AuraHandledException is rethrown untouched - it is already a message meant for this user.
 *     2. PayForceIssueException carries a message the service wrote for a human, so it is copied
 *        into an AuraHandledException verbatim. This is the whole refusal vocabulary of the flow:
 *        unknown issue type, unknown priority, invalid email, missing payment, already-closed issue.
 *     3. Anything else - a DML exception, a QueryException, a null dereference - is logged with its
 *        type and message and replaced with a generic sentence. A raw platform exception reaching a
 *        toast tells an attacker about the schema and tells a payer nothing.
 *
 * ROW SHAPE (UNIVERSAL RULE 6)
 *   IssueRow exposes every member as `@AuraEnabled public`, including when it travels inside a
 *   collection. `isClosed` comes from the platform's own Case.IsClosed rather than from comparing the
 *   status text, so an org that renamed its closed status still renders the badge correctly.
 *
 * NULL PAYMENT ID IS NOT A REFUSAL
 *   getIssuesForPayment returns an empty list for a null id instead of throwing. A `@wire` bound to
 *   `$recordId` fires once before the record id resolves, and a refusal there would put a red toast
 *   on the screen every time the page loads. The write methods do refuse a null id, because a click
 *   on a button that had nothing selected is a real mistake worth reporting.
 *
 * NAMESPACE
 *   Direct, statically compiled field access throughout (`issue.CaseNumber`) - never
 *   getPopulatedFieldsAsMap() or sObject.get('Field__c'), whose keys carry the GatewayForce prefix in
 *   this org.
 *
 * SHARING
 *   `with sharing`, per UNIVERSAL RULE 8. The service is `with sharing` too; both are stated so that
 *   neither can be widened by accident when the other is edited.
 */
public with sharing class PayForceIssueController {
    // ================================================================================
    // ROW WRAPPER
    // ================================================================================

    /**
     * One issue as the Raise Issue panel renders it. Every member is `@AuraEnabled public` per
     * UNIVERSAL RULE 6.
     *
     * `caseNumber` is the human-facing reference an agent asks for on the phone; `id` is what the
     * component navigates with. Both are carried because the panel needs each for a different job.
     */
    public class IssueRow {
        @AuraEnabled
        public Id id;

        @AuraEnabled
        public String caseNumber;

        @AuraEnabled
        public String subject;

        @AuraEnabled
        public String status;

        @AuraEnabled
        public String priority;

        @AuraEnabled
        public DateTime createdDate;

        @AuraEnabled
        public Boolean isClosed;

        /**
         * Every field read here is on the field list PayForceIssueService queries, which is why both
         * of its loaders select the same columns. Reading a field a query did not ask for throws
         * SObjectException, so the two lists are kept deliberately identical.
         */
        public IssueRow(Case issue) {
            this.id = issue.Id;
            this.caseNumber = issue.CaseNumber;
            this.subject = issue.Subject;
            this.status = issue.Status;
            this.priority = issue.Priority;
            this.createdDate = issue.CreatedDate;
            // Normalised rather than passed through: IsClosed is never null on a queried Case, but a
            // null here would render as an empty badge instead of an open one.
            this.isClosed = (issue.IsClosed == true);
        }
    }

    // ================================================================================
    // TEXT
    // ================================================================================

    private static final String RAISE_FAILED_MESSAGE = 'That issue could not be raised. Please try again, and contact your administrator if it keeps failing.';

    private static final String LIST_FAILED_MESSAGE = 'The issues on this payment could not be loaded. Please try again, and contact your administrator if it keeps failing.';

    private static final String RESOLVE_FAILED_MESSAGE = 'That issue could not be resolved. Please try again, and contact your administrator if it keeps failing.';

    // ================================================================================
    // raiseIssue
    // ================================================================================

    /**
     * Raises a support issue against a payment and returns it as one row, so the panel can prepend a
     * line instead of re-querying the list.
     *
     * Not cacheable - it writes (UNIVERSAL RULE 4).
     *
     * @param issueType    one of Payment Not Received, Wrong Amount, Duplicate Charge, Refund
     *                     Request, Other. Matched case-insensitively; anything else is refused by
     *                     name with the legal values listed.
     * @param priority     High, Medium or Low. Blank becomes Medium.
     * @param description  the reporter's own words. Optional.
     * @param contactEmail where support should reply. Optional, validated when present.
     */
    @AuraEnabled
    public static IssueRow raiseIssue(Id paymentId, String issueType, String priority, String description, String contactEmail) {
        try {
            return new IssueRow(PayForceIssueService.raiseIssue(paymentId, issueType, priority, description, contactEmail));
        } catch (AuraHandledException e) {
            throw e;
        } catch (PayForceIssueService.PayForceIssueException e) {
            throw auraError(e.getMessage());
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceIssueController.raiseIssue failed for payment ' +
                    paymentId +
                    ' - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
            throw auraError(RAISE_FAILED_MESSAGE);
        }
    }

    // ================================================================================
    // getIssuesForPayment
    // ================================================================================

    /**
     * The issues raised against one payment, newest first. Empty when there are none, when the
     * payment cannot be seen, and when the id is null - see the class header.
     *
     * `cacheable=true` per UNIVERSAL RULE 4: this is a read that feeds a list.
     */
    @AuraEnabled(cacheable=true)
    public static List<IssueRow> getIssuesForPayment(Id paymentId) {
        try {
            List<IssueRow> rows = new List<IssueRow>();
            for (Case issue : PayForceIssueService.issuesForPayment(paymentId)) {
                rows.add(new IssueRow(issue));
            }
            return rows;
        } catch (AuraHandledException e) {
            throw e;
        } catch (PayForceIssueService.PayForceIssueException e) {
            throw auraError(e.getMessage());
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceIssueController.getIssuesForPayment failed for payment ' +
                    paymentId +
                    ' - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
            throw auraError(LIST_FAILED_MESSAGE);
        }
    }

    // ================================================================================
    // resolveIssue
    // ================================================================================

    /**
     * Closes an issue, records the resolution note on it and returns the closed row.
     *
     * Not cacheable - it writes. An issue that is already closed is refused rather than closed twice,
     * so a double click cannot fire the resolved notification at the payer a second time.
     *
     * @param resolutionNote free text. Optional; a blank note is recorded as such.
     */
    @AuraEnabled
    public static IssueRow resolveIssue(Id caseId, String resolutionNote) {
        try {
            return new IssueRow(PayForceIssueService.resolveIssue(caseId, resolutionNote));
        } catch (AuraHandledException e) {
            throw e;
        } catch (PayForceIssueService.PayForceIssueException e) {
            throw auraError(e.getMessage());
        } catch (Exception e) {
            System.debug(
                LoggingLevel.ERROR,
                'PayForceIssueController.resolveIssue failed for case ' +
                    caseId +
                    ' - ' +
                    e.getTypeName() +
                    ': ' +
                    e.getMessage()
            );
            throw auraError(RESOLVE_FAILED_MESSAGE);
        }
    }

    // ================================================================================
    // HELPERS
    // ================================================================================

    /**
     * UNIVERSAL RULE 5, in one place.
     *
     * setMessage is called as well as the constructor because AuraHandledException reports
     * "Script-thrown exception" from getMessage() in several contexts otherwise - including inside a
     * test, which would make every message assertion in PayForceIssueControllerTest vacuous.
     */
    private static AuraHandledException auraError(String message) {
        AuraHandledException error = new AuraHandledException(message);
        error.setMessage(message);
        return error;
    }
}
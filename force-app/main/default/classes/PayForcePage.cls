/**
 * PayForcePage
 * ------------
 * The single paging envelope every GatewayForce list controller returns, so that every list LWC can
 * read `records`, `totalCount`, `pageNumber`, `pageSize`, `hasNext` and `hasPrevious` without
 * knowing or caring which controller produced them.
 *
 * The member list and the constructor signature are fixed by the backend contract and must not
 * be extended - a new member here changes the shape every list component consumes.
 *
 * SHARING
 *   Declared `public class` with no sharing keyword, exactly as the contract specifies. That is
 *   the written reason UNIVERSAL RULE 8 asks for: this is a pure in-memory data-transfer object.
 *   It runs no SOQL and no DML, reads no record and describes no schema, so there is nothing for
 *   a sharing declaration to govern. Enforcing sharing is the job of the controller that queries
 *   the rows and then builds the page.
 *
 * NAMESPACE
 *   Nothing in this class resolves a field name at runtime, so the org's `GatewayForce` prefix
 *   never enters the picture here. Callers must keep it that way when they build their row
 *   wrappers: use direct field access (`payment.Merchant__c`), never
 *   `getPopulatedFieldsAsMap().get('Merchant__c')` or `record.get('Merchant__c')`, both of which
 *   are keyed `GatewayForce__Merchant__c` in this org and will silently miss.
 *
 * BUILDING THE RECORDS LIST
 *   `records` is typed `List<Object>` by the contract. Apex collections are invariant, so a
 *   `List<TransactionRow>` cannot be handed to a `List<Object>` parameter. Build the list as
 *   `List<Object>` from the start:
 *
 *       List<Object> rows = new List<Object>();
 *       for (Payment__c p : pagedPayments) {
 *           rows.add(new TransactionRow(p));
 *       }
 *       return new PayForcePage(rows, totalCount, pageNumber, pageSize);
 *
 *   Every member of a row wrapper still has to be `@AuraEnabled public` (UNIVERSAL RULE 6) -
 *   erasing the element type here does not exempt the elements from that rule.
 *
 * PAGING MATHS  (all of it asserted by PayForcePageTest)
 *   `pageNumber` is 1-based. `records` carries the current page only, never the whole result set;
 *   `totalCount` is the size of the whole result set, which is why it comes from a separate
 *   COUNT() query rather than from `records.size()`.
 *
 *       hasNext     = (pageNumber * pageSize) < totalCount
 *       hasPrevious = pageNumber > 1 AND totalCount > 0
 *
 *   The last page is therefore the one where the rows consumed so far reach or pass the total,
 *   which holds both when the total divides evenly by the page size and when the final page is
 *   short. An empty result set is one empty page: both flags are false whatever page number was
 *   asked for, because there is nowhere to page to and a Next or Previous button on an empty
 *   list is a dead control.
 *
 * DEFENSIVE NORMALISATION
 *   pageNumber and pageSize arrive from the client, so this constructor never trusts them:
 *     - a null `records` list becomes an empty list, never null, so the LWC can always iterate;
 *     - a null `totalCount` falls back to the size of the page supplied;
 *     - a negative `totalCount` is floored at zero;
 *     - a null or non-positive `pageNumber` becomes 1;
 *     - a null or non-positive `pageSize` becomes 25.
 *   This is a floor under a bug, not the page-size clamp itself: each controller still clamps
 *   pageSize to its own documented range (1..200 for the transaction list) before it queries,
 *   because the query is what a huge page size actually hurts.
 */
public class PayForcePage {
    /** Matches the default page size the list controllers document. */
    private static final Integer DEFAULT_PAGE_SIZE = 25;

    /** Paging is 1-based, not 0-based, because the page number is shown to a human. */
    private static final Integer FIRST_PAGE_NUMBER = 1;

    /** The current page of rows. Never null. Element type is the caller's row wrapper. */
    @AuraEnabled
    public List<Object> records;

    /** Size of the whole result set, not of this page. */
    @AuraEnabled
    public Integer totalCount;

    /** 1-based number of the page held in `records`. */
    @AuraEnabled
    public Integer pageNumber;

    /** Rows per page used to produce this page. */
    @AuraEnabled
    public Integer pageSize;

    /** True when at least one row sits after this page. */
    @AuraEnabled
    public Boolean hasNext;

    /** True when at least one row sits before this page. */
    @AuraEnabled
    public Boolean hasPrevious;

    /**
     * @param records    the rows of the current page only, already sliced by the caller
     * @param totalCount the size of the whole result set, from a COUNT() query
     * @param pageNumber 1-based page number the caller was asked for
     * @param pageSize   rows per page the caller used to slice
     */
    public PayForcePage(List<Object> records, Integer totalCount, Integer pageNumber, Integer pageSize) {
        this.records = (records == null) ? new List<Object>() : records;
        this.totalCount = (totalCount == null) ? this.records.size() : Math.max(0, totalCount);
        this.pageNumber = (pageNumber == null || pageNumber < FIRST_PAGE_NUMBER) ? FIRST_PAGE_NUMBER : pageNumber;
        this.pageSize = (pageSize == null || pageSize < 1) ? DEFAULT_PAGE_SIZE : pageSize;

        // Widened to Long deliberately, by assignment rather than by cast. Both operands come from
        // the client, and an Integer multiply of two large values silently overflows to a negative
        // number - which would report a next page that does not exist and hand the user an endless
        // pager. PayForcePageTest pins the 65536 x 32768 case that wraps to exactly -2147483648.
        Long currentPage = this.pageNumber;
        Long rowsPerPage = this.pageSize;
        Long rowsConsumed = currentPage * rowsPerPage;

        this.hasNext = rowsConsumed < this.totalCount;
        this.hasPrevious = this.pageNumber > FIRST_PAGE_NUMBER && this.totalCount > 0;
    }
}
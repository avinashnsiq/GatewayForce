import { LightningElement, api } from 'lwc';
import { stash } from 'c/payforceLinkStash';

/**
 * payforceLinkLanding
 * --------------------
 * The one page in this flow that is deliberately Public. It reads nothing from Salesforce and
 * writes nothing to it - no Apex import, no object access - so it needs no Guest sharing rule and
 * no Guest Apex class access to exist. Its only job is to get a payment link's token off the URL
 * and onto the Checkout page without a query string in between.
 *
 * WHY THIS PAGE HAS TO EXIST
 *   Checkout requires authentication, by decision - no Guest data access of any kind. That means
 *   an unauthenticated visitor to Checkout is redirected to /login by the platform itself, before
 *   Checkout's own component ever loads, and the platform's own startURL-based return trip does
 *   not reliably restore a query string - confirmed by watching the actual network requests, not
 *   assumed. There is no point in that round trip where Checkout's JavaScript can act, because it
 *   never runs before the redirect.
 *
 *   This page runs BEFORE that redirect, because it carries no login requirement. It stashes the
 *   token (via payforceLinkStash, shared with Checkout) and sends the payer on to Checkout with a
 *   bare URL - nothing left in the query string for the platform to lose. Checkout reads the stash
 *   back once the payer is authenticated and has actually arrived.
 *
 * checkoutPath is a design attribute, not a hardcoded constant, so moving Checkout to a different
 * page is an Experience Builder edit, not a code change.
 */

const TOKEN_KEYS = ['t', 'linkToken', 'c__linkToken', 'token'];
const RECORD_KEYS = ['id', 'c__id', 'recordId'];
const AUDIENCE_KEYS = ['audience', 'c__audience'];

export default class PayforceLinkLanding extends LightningElement {
    /** Where to send the payer once the token is stashed. Bound in Experience Builder. */
    @api checkoutPath = '/';

    
}



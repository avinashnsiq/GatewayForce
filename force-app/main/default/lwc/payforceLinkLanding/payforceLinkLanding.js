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

    connectedCallback() {
        try {
            const params = new URLSearchParams(window.location.search);
            const token = firstMatch(params, TOKEN_KEYS);
            if (token) {
                stash(token, firstMatch(params, RECORD_KEYS), firstMatch(params, AUDIENCE_KEYS));
            }
            // No token at all: nothing to stash. Checkout renders its own "not valid" state for
            // an empty token, so this page does not need a second copy of that message.
        } catch (e) {
            // Storage unavailable is not a reason to strand the payer here.
        }
        this.redirect();
    }

    redirect() {
        const path = (this.checkoutPath || '').trim() || '/';
        /*
         * replace(), not assign(): this hop is not a page the payer should ever land back on via
         * the browser's Back button - it carries a bearer token in its own URL, spent the moment
         * it is read, and a history entry pointing at it is a stale credential sitting in history
         * for no reason.
         */
        window.location.replace(path);
    }
}

function firstMatch(params, keys) {
    for (const key of keys) {
        const value = params.get(key);
        if (value && value.trim().length > 0) {
            return value.trim();
        }
    }
    return null;
}
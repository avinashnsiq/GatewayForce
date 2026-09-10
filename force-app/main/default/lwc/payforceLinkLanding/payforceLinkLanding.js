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
/** What the link is for beyond a plain one-time payment - e.g. 'recurring'. Optional: a link
 *  raised before this existed, or a one-time link, simply carries none. */
const KIND_KEYS = ['kind', 'c__kind'];

/** The one audience this page can currently forward. Compared lower-cased. */
const COMMUNITY_AUDIENCE = 'community';

export default class PayforceLinkLanding extends LightningElement {
    /** Where to send the payer once the token is stashed. Bound in Experience Builder. */
    @api checkoutPath = '/';

    /**
     * Declared but not read, and not removable.
     *
     * A previous change sent a Guest here to sign in and was reverted. Removing the property with
     * it was refused by the platform - "You can't remove the property tag(s) named 'loginPath'" -
     * because this component is placed on a page in both the development and the published site,
     * and a placed component's registered properties cannot be withdrawn from under it. Deleting
     * the component from the Link Landing page in Experience Builder first would release it.
     *
     * Left declared rather than orphaned in the meta file alone, which would not deploy: a
     * targetConfig property has to correspond to a public property here.
     */
    @api loginPath = '/login';

    /**
     * True when the link was raised for a Guest rather than a Community payer.
     *
     * Decided by the absence of audience=community, which is exactly how the link was minted: the
     * Community flow adds it and the Guest flow does not. Absence rather than any positive Guest
     * marker, so a link from an older build - or one an admin trimmed - is treated as Guest rather
     * than being sent somewhere it cannot go.
     */
    isGuest = false;

    connectedCallback() {
        let target = (this.checkoutPath || '').trim() || '/';
        try {
            const params = new URLSearchParams(window.location.search);
            const audience = firstMatch(params, AUDIENCE_KEYS);
            if (String(audience || '').toLowerCase() !== COMMUNITY_AUDIENCE) {
                /*
                 * Guest stops here, and is told so.
                 *
                 * This page is public, so nothing has to be signed in to read this message. The
                 * alternative - forwarding a Guest to Checkout - would put them in front of a login
                 * they have no account for, which says nothing true about why they cannot pay.
                 * No token is stashed and no redirect happens: there is nowhere yet to send them.
                 */
                this.isGuest = true;
                return;
            }

            const token = firstMatch(params, TOKEN_KEYS);
            if (token) {
                const recordId = firstMatch(params, RECORD_KEYS);
                const kind = firstMatch(params, KIND_KEYS);
                stash(token, recordId, firstMatch(params, AUDIENCE_KEYS), kind);
                /*
                 * The token rides to Checkout two ways, because each carrier fails on its own.
                 *
                 * The stash survives a redirect that drops the query string, but it does not
                 * reliably survive the change of session the login itself performs - observed
                 * directly: the payer landed on Checkout authenticated, with the store empty and
                 * the page reporting the link as invalid. The query string survives the change of
                 * session, because it is nothing but the address, but the platform's own login
                 * return trip is the thing that can drop it.
                 *
                 * Neither is trustworthy alone and they fail for unrelated reasons, so both are
                 * used and Checkout takes whichever arrives - it already prefers the URL and falls
                 * back to the stash. No new exposure: this is the same token the payer's own
                 * emailed link already carried in its URL.
                 */
                target = withLink(target, token, recordId, kind);
            }
            // No token at all: nothing to carry. Checkout renders its own "not valid" state for
            // an empty token, so this page does not need a second copy of that message.
        } catch (e) {
            // Storage unavailable is not a reason to strand the payer here.
        }
        this.redirect(target);
    }

    redirect(target) {
        /*
         * replace(), not assign(): this hop is not a page the payer should ever land back on via
         * the browser's Back button - it carries a bearer token in its own URL, spent the moment
         * it is read, and a history entry pointing at it is a stale credential sitting in history
         * for no reason.
         */
        window.location.replace(target || '/');
    }
}

/** Appends the link to the checkout address, respecting a path that already carries a query. */
function withLink(path, token, recordId, kind) {
    const join = path.includes('?') ? '&' : '?';
    let query = 't=' + encodeURIComponent(token);
    if (recordId) {
        query += '&id=' + encodeURIComponent(recordId);
    }
    if (kind) {
        query += '&kind=' + encodeURIComponent(kind);
    }
    return path + join + query;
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
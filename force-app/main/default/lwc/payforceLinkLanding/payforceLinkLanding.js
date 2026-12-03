import { LightningElement, api } from 'lwc';
import visitorIsGuest from '@salesforce/user/isGuest';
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
 * SIGNING IN, FOR A RECURRING LINK
 *   A recurring link sends its payer to Login before Checkout, and does so from here rather than
 *   relying on Checkout's own RequiresLogin route. Route access is a published setting: it has been
 *   RequiresLogin in this org's metadata throughout and an unauthenticated visitor still rendered
 *   Checkout, because the live site serves the last published version and a metadata deploy only
 *   updates the draft. What the payer saw then was "This payment link is not valid" - the Guest user
 *   can read no Payment_Link__c, so a good link resolves to nothing and the checkout says the only
 *   thing it can. A dead end, with no sign-in prompt anywhere on it.
 *
 *   Only recurring. Every other link still behaves exactly as it did, gate and all, because a
 *   subscription is the case where being signed in is not merely how the payer sees the page: it is
 *   what ties the person authorising the first billing cycle to the account billed on every one
 *   after it. The platform's gate stays a second line rather than the only one.
 *
 * checkoutPath and loginPath are design attributes, not hardcoded constants, so moving either page
 * is an Experience Builder edit, not a code change.
 */

const TOKEN_KEYS = ['t', 'linkToken', 'c__linkToken', 'token'];
const RECORD_KEYS = ['id', 'c__id', 'recordId'];
const AUDIENCE_KEYS = ['audience', 'c__audience'];
/** What the link is for beyond a plain one-time payment - e.g. 'recurring'. Optional: a link
 *  raised before this existed, or a one-time link, simply carries none. */
const KIND_KEYS = ['kind', 'c__kind'];

/** The one audience this page can currently forward. Compared lower-cased. */
const COMMUNITY_AUDIENCE = 'community';

/** The one kind that signs its payer in from here rather than at the Checkout route. */
const KIND_RECURRING = 'recurring';

export default class PayforceLinkLanding extends LightningElement {
    /** Where to send the payer once the token is stashed. Bound in Experience Builder. */
    @api checkoutPath = '/';

    /**
     * Where a recurring link's payer is sent to sign in, with the checkout address as the startURL.
     *
     * Kept when the earlier all-links version of this redirect was reverted, because the platform
     * refused to remove a property from a component already placed on a page. It has a reader
     * again now - see the class header on why recurring alone uses it.
     */
    @api loginPath = '/login';

    /**
     * Where a Guest link's payer is sent. Public, so they arrive able to pay without an account.
     *
     * A design attribute rather than a constant, for the same reason checkoutPath is one: moving
     * the guest checkout page is an Experience Builder edit, not a code change.
     */
    @api guestCheckoutPath = '/guest-checkout';

    connectedCallback() {
        let target = (this.checkoutPath || '').trim() || '/';
        try {
            const params = new URLSearchParams(window.location.search);
            const audience = firstMatch(params, AUDIENCE_KEYS);
            if (String(audience || '').toLowerCase() !== COMMUNITY_AUDIENCE) {
                /*
                 * Guest goes to the guest checkout, which is a different page from the Community
                 * one and Public where that is RequiresLogin.
                 *
                 * The two audiences part here and nowhere else. Below this branch nothing changes:
                 * a Community payer still stashes, still hops to /checkout, still signs in first
                 * for a recurring link. What used to stand here was a placeholder saying the guest
                 * feature was in progress - a dead end on a page a real payer was sent to.
                 *
                 * Forwarding them to the Community checkout instead would put them in front of a
                 * login they have no account for, which is why that was never the fix. The guest
                 * checkout needs no account, so there is somewhere to send them now.
                 */
                const guestTarget = (this.guestCheckoutPath || '').trim() || '/guest-checkout';
                const guestToken = firstMatch(params, TOKEN_KEYS);
                if (guestToken) {
                    const guestRecordId = firstMatch(params, RECORD_KEYS);
                    const guestKind = firstMatch(params, KIND_KEYS);
                    try {
                        stash(guestToken, guestRecordId, audience, guestKind);
                    } catch (e) {
                        // Storage unavailable - a private window, or a browser blocking site data.
                        // The query string below carries the token on its own and there is no login
                        // in the guest flow to lose it across, so this costs nothing here.
                    }
                    this.redirect(withLink(guestTarget, guestToken, guestRecordId, guestKind));
                    return;
                }
                // No token to carry. The guest checkout renders its own "not valid" state for an
                // empty token, so this page does not need a second copy of that message.
                this.redirect(guestTarget);
                return;
            }

            const token = firstMatch(params, TOKEN_KEYS);
            if (token) {
                const recordId = firstMatch(params, RECORD_KEYS);
                const kind = firstMatch(params, KIND_KEYS);
                try {
                    stash(token, recordId, firstMatch(params, AUDIENCE_KEYS), kind);
                } catch (e) {
                    // Storage unavailable - a private window, or a browser blocking site data. The
                    // query string below is the other carrier and does not need it; caught here
                    // rather than at the outer catch so losing the stash cannot also skip the
                    // sign-in redirect, which is the one thing a Guest cannot do without.
                }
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

                /*
                 * Not signed in yet, and this is a subscription: send them to sign in rather than
                 * to a Checkout that will turn them away. isGuest is the same UserType signal
                 * PayForceCheckoutController.isUnauthenticated() reads server-side, available here
                 * from the scoped module without a round trip.
                 *
                 * startURL is the full checkout address including the token, so the platform returns
                 * them to the payment they were sent rather than to the site's home page. The stash
                 * written above still matters and is not redundant: the login is a change of
                 * session, and the return trip has been observed dropping the query string - each
                 * carrier covers the other's failure, exactly as the note above describes.
                 */
                if (visitorIsGuest && String(kind || '').toLowerCase() === KIND_RECURRING) {
                    const login = (this.loginPath || '/login').trim() || '/login';
                    this.redirect(
                        login + (login.includes('?') ? '&' : '?') + 'startURL=' + encodeURIComponent(target)
                    );
                    return;
                }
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
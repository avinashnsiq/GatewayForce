/**
 * payforceCaptureButton
 * ---------------------
 * The Manual-capture commit control: one button carrying three stacked faces - idle, loading
 * and done - that cross-fade in place while the button keeps a single fixed size.
 *
 * THE PARENT OWNS THE STATE. This is the whole design rule of the component. A click emits
 * `pfcommit` and nothing else happens: the face does not change, no spinner appears, nothing
 * is disabled. payforceCheckout decides what the click meant, and drives the face with the
 * three imperative methods below. The button therefore can never sit spinning over a callout
 * that already failed, and can never claim "Held" for an authorisation that never happened -
 * the only thing that can put it into the done face is the parent, after Apex said yes.
 *
 * Public API - exactly the four properties, three methods and one event in the build contract:
 *   label        String   idle face text,    default 'Authorise and hold'
 *   loadingLabel String   loading face text, default 'Authorising'
 *   doneLabel    String   done face text,    default 'Held'
 *   disabled     Boolean  parent-forced unavailability, independent of the face
 *   startLoading()        @api  show the loading face
 *   markDone()            @api  show the done face and draw the checkmark
 *   reset()               @api  return to the idle face, clickable again
 *   pfcommit              CustomEvent, fired on click, only while idle
 *
 * The visual work - the cross-fade, the stroke-dashoffset checkmark, the hover sheen, the
 * :active scale of .976 and the :focus-visible ring - all lives in payforceCaptureButton.css
 * and is selected by the single state class this file puts on the button. Every colour is read
 * through var(--pf-*) with an Inverted-theme fallback, so the button is correct standalone and
 * re-themes the instant payforceCheckout writes the custom properties onto its host.
 *
 * No Apex, no wire, no card data. The button never sees a card number, a CVV or a token - it
 * only announces that the user asked to commit.
 */
import { LightningElement, api } from 'lwc';

/** The three faces. These strings are also the state-class suffix, e.g. `pf-capture--loading`. */
const PHASE_IDLE = 'idle';
const PHASE_LOADING = 'loading';
const PHASE_DONE = 'done';

/** Contract defaults. */
const DEFAULT_LABEL = 'Authorise and hold';
const DEFAULT_LOADING_LABEL = 'Authorising';
const DEFAULT_DONE_LABEL = 'Held';

export default class PayforceCaptureButton extends LightningElement {
    /** Idle face text - what the user is being asked to do. */
    @api label = DEFAULT_LABEL;

    /** Loading face text - shown from startLoading() until markDone() or reset(). */
    @api loadingLabel = DEFAULT_LOADING_LABEL;

    /** Done face text - shown from markDone() until reset(). */
    @api doneLabel = DEFAULT_DONE_LABEL;

    /**
     * Parent-forced unavailability, e.g. while the checkout context is still loading or the
     * link turned out to be invalid. Orthogonal to the face: a disabled button still shows
     * whichever face the parent last selected.
     */
    @api disabled = false;

    /**
     * Which face is showing. Private and reactive; the only writers are the three @api methods,
     * which is what makes "the button never self-advances" true rather than merely intended.
     */
    phase = PHASE_IDLE;

    /* ---------------------------------------------------------------------------------------
     * Imperative API - the parent's three levers
     * ------------------------------------------------------------------------------------- */

    /** Cross-fade to the loading face. Called by the parent immediately before the callout. */
    @api
    startLoading() {
        this.phase = PHASE_LOADING;
    }

    /** Cross-fade to the done face and draw the checkmark. Only ever called after real success. */
    @api
    markDone() {
        this.phase = PHASE_DONE;
    }

    /** Return to the idle face, clickable again. Called after a failure, or to retry. */
    @api
    reset() {
        this.phase = PHASE_IDLE;
    }

    /* ---------------------------------------------------------------------------------------
     * Resolved public values
     *
     * Null and undefined mean "not supplied" and restore the default; an explicit empty string
     * is honoured, because a caller blanking a face is making a deliberate choice. Public
     * properties are never mutated in place - the parent owns what it passed in.
     * ------------------------------------------------------------------------------------- */

    /** @returns {string} idle face text */
    get resolvedLabel() {
        return this.resolveText(this.label, DEFAULT_LABEL);
    }

    /** @returns {string} loading face text */
    get resolvedLoadingLabel() {
        return this.resolveText(this.loadingLabel, DEFAULT_LOADING_LABEL);
    }

    /** @returns {string} done face text */
    get resolvedDoneLabel() {
        return this.resolveText(this.doneLabel, DEFAULT_DONE_LABEL);
    }

    /**
     * Coerces `disabled` to a real boolean. A template that writes disabled="false" hands over
     * the *string* 'false', which is truthy and would silently lock the button forever, so that
     * one string is treated as the boolean it plainly means.
     *
     * @returns {boolean} true when the parent has forced the control unavailable
     */
    get isDisabled() {
        if (typeof this.disabled === 'string') {
            const normalised = this.disabled.trim().toLowerCase();
            return normalised !== 'false' && normalised !== '';
        }
        return Boolean(this.disabled);
    }

    /* ---------------------------------------------------------------------------------------
     * Rendering
     * ------------------------------------------------------------------------------------- */

    /**
     * One state class drives every visual difference between the faces, so the stylesheet owns
     * the transitions and this file owns no geometry, no colour and no timing.
     *
     * @returns {string} the button's class attribute
     */
    get buttonClass() {
        return `pf-capture pf-capture--${this.phase}`;
    }

    /**
     * The accessible name. The three faces are aria-hidden - leaving them exposed would make
     * the button announce all three labels at once - so the name is supplied here and always
     * matches the face the user can actually see.
     *
     * @returns {string} the label of the visible face
     */
    get activeLabel() {
        if (this.phase === PHASE_LOADING) {
            return this.resolvedLoadingLabel;
        }
        if (this.phase === PHASE_DONE) {
            return this.resolvedDoneLabel;
        }
        return this.resolvedLabel;
    }

    /**
     * Loading and done are refusal states, but they are NOT expressed with the native disabled
     * attribute: browsers blur a control the moment it becomes disabled, so a keyboard user who
     * pressed Enter would be dumped back to the top of the page mid-callout. aria-disabled
     * refuses the click while keeping focus where the user put it, and handleClick enforces it.
     *
     * @returns {string} 'true' when a click must not commit
     */
    get ariaDisabled() {
        return this.isDisabled || this.phase !== PHASE_IDLE ? 'true' : 'false';
    }

    /** @returns {string} 'true' only while the callout the parent started is in flight */
    get ariaBusy() {
        return this.phase === PHASE_LOADING ? 'true' : 'false';
    }

    /**
     * Text for the off-screen live region. Idle is deliberately silent: announcing the idle
     * label on first render, and again on every reset, would be noise rather than information.
     * Only the two states the user cannot otherwise detect are spoken.
     *
     * @returns {string} the announcement, or an empty string for silence
     */
    get assistiveText() {
        if (this.phase === PHASE_LOADING) {
            return this.resolvedLoadingLabel;
        }
        if (this.phase === PHASE_DONE) {
            return this.resolvedDoneLabel;
        }
        return '';
    }

    /* ---------------------------------------------------------------------------------------
     * Events
     * ------------------------------------------------------------------------------------- */

    /**
     * The whole behaviour of the component: while idle, ask the parent to commit. While
     * loading, done, or disabled, do nothing at all - no event, and no state change either.
     *
     * The guard is not redundant with aria-disabled, which is advisory only: a stray
     * programmatic .click(), or a click landing during the cross-fade, still arrives here.
     */
    handleClick() {
        if (this.isDisabled || this.phase !== PHASE_IDLE) {
            return;
        }
        this.dispatchEvent(new CustomEvent('pfcommit'));
    }

    /* ---------------------------------------------------------------------------------------
     * Internals
     * ------------------------------------------------------------------------------------- */

    /**
     * @param {*} value        the value the parent supplied
     * @param {string} fallback the contract default
     * @returns {string} value as a string, or the fallback when nothing was supplied
     */
    resolveText(value, fallback) {
        return value === null || value === undefined ? fallback : String(value);
    }
}
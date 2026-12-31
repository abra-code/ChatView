// The settings of a chat that its host declares: a port of ChatConfiguration.swift of the ChatView package. No DOM.
//
// `protocol` and `transport` are not among them, and naming them there does nothing: the host gives those at run
// time, through the channel `config` (ChatChannels.js). A document is data, and must not name what the page connects to.

const ALIGNMENTS = ["single", "dual"];
const SUBMIT_POLICIES = ["return", "modifier-return", "shift-return-newline"];
const SURFACE_MODES = ["inline", "collapsed", "hidden", "panel"];
const REMOTE_IMAGES = ["automatic", "on-click", "never"];

const DEFAULT_ROLES = {
    local: { side: "trailing", label: "You", tint: "accent" },
    agent: { side: "leading", label: "Agent", tint: "secondary" },
    remote: { side: "leading", label: "", tint: "secondary" },
    system: { side: "center", label: "", tint: "secondary" },
};

/**
 * The settings in `properties`, each with its default. As in Swift, a value of the wrong type or
 * an unknown one counts as absent, without a warning; `remoteImages` and `remoteAvatars` are the exceptions.
 */
export function chatConfiguration(properties, logger) {
    const appearance = section(properties, "appearance");
    const features = section(properties, "features");
    const input = section(properties, "input");
    const alignment = choice(appearance, "alignment", ALIGNMENTS, "single");
    return {
        alignment,
        showRoleLabels: flag(appearance, "showRoleLabels", true),
        theme: text(appearance, "theme", "auto"),
        // On in the messaging layout, off in the other, unless the document says.
        showTimestamps: flag(appearance, "showTimestamps", alignment === "dual"),
        showAvatars: flag(appearance, "showAvatars", false),
        showDeliveryStatus: flag(appearance, "showDeliveryStatus", true),
        roles: roleStyles(section(properties, "roles")),
        features: {
            reactions: flag(features, "reactions", false),
            editing: flag(features, "editing", false),
            deletion: flag(features, "deletion", false),
            replies: flag(features, "replies", false),
        },
        inputEnabled: flag(input, "enabled", true),
        placeholder: text(input, "placeholder", "Message"),
        submitOn: choice(input, "submitOn", SUBMIT_POLICIES, "return"),
        surfaces: surfaceModes(section(properties, "surfaces"), logger),
        remoteImages: remoteImages(ownValue(properties, "remoteImages"), logger),
        remoteAvatars: remoteAvatars(ownValue(properties, "remoteAvatars"), logger),
        readOnly: flag(properties, "readOnly", false),
        showFindBar: flag(properties, "showFindBar", true),
        // A transcript for previews and tests, as it is written; the store reads it once.
        initialContent: ownValue(properties, "content"),
    };
}

function surfaceModes(surfaces, logger) {
    let plan = choice(surfaces, "plan", SURFACE_MODES, "panel");
    if (plan === "inline") {
        logger.log("Chat surfaces.plan 'inline' is not a plan presentation (the plan is a pinned status surface); rendering as panel", "verbose");
        plan = "panel";
    }
    let diffs = choice(surfaces, "diffs", SURFACE_MODES, "inline");
    if (diffs === "collapsed" || diffs === "panel") {
        logger.log(`Chat surfaces.diffs '${diffs}' renders inline (the tool card's fold covers collapsing; a diff panel is a later surface)`, "verbose");
        diffs = "inline";
    }
    return {
        toolCalls: choice(surfaces, "toolCalls", SURFACE_MODES, "inline"),
        thoughts: choice(surfaces, "thoughts", SURFACE_MODES, "collapsed"),
        plan,
        diffs,
    };
}

// Whoever sets the key means to restrict fetching, so a typo, false or null must not turn the protection off.
function remoteImages(value, logger) {
    if (value === undefined) return "automatic";
    if (REMOTE_IMAGES.includes(value)) return value;
    const shown = typeof value === "string" ? value : JSON.stringify(value);
    logger.log(`Chat remoteImages '${shown}' is not automatic, on-click or never; using on-click`, "warning");
    return "on-click";
}

// An avatar is not what a message says, and it has nothing to click, so it has a setting of its own: automatic or never.
function remoteAvatars(value, logger) {
    if (value === undefined || value === "automatic") return "automatic";
    if (value === "never") return "never";
    const shown = typeof value === "string" ? value : JSON.stringify(value);
    logger.log(`Chat remoteAvatars '${shown}' is not automatic or never; using never`, "warning");
    return "never";
}

// A message has one of these four roles, so a style for another name could never be used.
function roleStyles(roles) {
    return Object.fromEntries(Object.entries(DEFAULT_ROLES).map(([role, base]) => {
        const style = section(roles, role);
        return [role, { side: text(style, "side", base.side), label: text(style, "label", base.label), tint: text(style, "tint", base.tint) }];
    }));
}

// MARK: - Reading a property

/** The object's own value for `name`: one it inherits, such as "constructor", is none. */
const ownValue = (object, name) => (Object.hasOwn(object, name) ? object[name] : undefined);

const ofType = (object, name, type, fallback) => {
    const value = ownValue(object, name);
    return typeof value === type ? value : fallback;
};
const flag = (object, name, fallback) => ofType(object, name, "boolean", fallback);
const text = (object, name, fallback) => ofType(object, name, "string", fallback);

function choice(object, name, choices, fallback) {
    const value = ownValue(object, name);
    return choices.includes(value) ? value : fallback;
}

function section(object, name) {
    const value = ownValue(object, name);
    return typeof value === "object" && value !== null && !Array.isArray(value) ? value : {};
}

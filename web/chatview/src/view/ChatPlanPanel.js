// The plan of an agent, over the transcript: what it is going to do, how far each step is, and in the caption how many are
// done. The agent sends the whole plan each time. As PlanPanel in ChatView on Apple, except that a long plan scrolls: it
// would leave no room for the conversation.

import { ChatDisclosure } from "./ChatDisclosure.js";
import { make, prose, statusSign } from "./ChatParts.js";

const CHECKLIST = "M3 6l1.5 1.5 3-3M11 6h10M3 12.5l1.5 1.5 3-3M11 12.5h10M4 19h3M11 19h10";

export class ChatPlanPanel {
    #store;
    #rows = []; // { entry, node }, one for each step
    #list = make("div", "cv-plan-list");
    #disclosure;

    constructor(store) {
        this.#store = store;
        this.#list.setAttribute("role", "list");
        this.#disclosure = new ChatDisclosure(CHECKLIST, this.#list, store.configuration.surfaces.plan !== "collapsed", () => this.#measure());
        this.node = make("div", "cv-plan", this.#disclosure.node);
        this.#update();
        store.subscribe(({ kind, name }) => {
            if (kind === "status" && name === "plan") this.#update();
        });
        // The chat can become lower, and the list scroll, with no other change.
        new ResizeObserver(() => this.#measure()).observe(this.#list);
    }

    #update() {
        const { plan } = this.#store.status;
        this.node.hidden = plan.length === 0 || this.#store.configuration.surfaces.plan === "hidden";
        this.#disclosure.title = `Plan (${plan.filter(({ status }) => status === "completed").length}/${plan.length})`;
        // A step that is as it was keeps its row: a spinner would begin its turn again.
        const before = this.#rows;
        this.#rows = plan.map((entry, index) => {
            const { entry: { content, status } = {}, node } = before[index] ?? {};
            return content === entry.content && status === entry.status ? before[index] : { entry, node: row(entry) };
        });
        // Not replaceChildren: a row that is taken out of the page, even to be put back at once, starts its spinner anew.
        const nodes = this.#rows.map(({ node }) => node);
        for (const { node } of before) if (!nodes.includes(node)) node.remove();
        nodes.forEach((node, index) => {
            if (this.#list.children[index] !== node) this.#list.insertBefore(node, this.#list.children[index] ?? null);
        });
        this.#measure();
    }

    // A list that scrolls can be scrolled by the keyboard.
    #measure() {
        if (this.#list.scrollHeight > this.#list.clientHeight) this.#list.tabIndex = 0;
        else this.#list.removeAttribute("tabindex");
    }
}

function row({ content, status }) {
    const sign = status === "pending" ? statusSign(status, "M12 2a10 10 0 1 0 0 20a10 10 0 1 0 0-20") : statusSign(status);
    const node = make("div", `cv-plan-entry cv-plan-${status}`, sign, prose("span", "cv-plan-text", content));
    node.setAttribute("role", "listitem");
    return node;
}

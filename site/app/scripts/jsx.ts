// Mounts the components, each with its own library. An app usually has just one of these.
import { define } from "../../../pkg/ziex/src/jsx";
import * as components from "../components";

import { createElement } from "react";
import { createRoot } from "react-dom/client";

define(components.react, (element) => {
    const root = createRoot(element);
    return {
        render: (component, props) => root.render(createElement(component, props)),
        unmount: () => root.unmount(),
    };
});

import * as preact from "preact";

define(components.preact, (element) => ({
    render: (component, props) => preact.render(preact.h(component, props), element),
    unmount: () => preact.render(null, element),
}));

import * as vue from "vue";

define(components.vue, (element) => {
    const current = vue.shallowRef({});
    let app: vue.App | undefined;
    return {
        render(component, props) {
            current.value = props;
            if (app) return;
            app = vue.createApp(() => vue.h(component, current.value));
            app.mount(element);
        },
        unmount: () => app?.unmount(),
    };
});

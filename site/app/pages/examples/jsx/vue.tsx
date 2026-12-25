/** @jsxImportSource vue */
import { defineComponent, ref } from "vue";

export const VueCounter = defineComponent(({ initial }: { initial: number }) => {
    const count = ref(initial);

    return () => (
        <form>
            <button type="button" onClick={() => count.value--}>Decrement</button>
            <button class="example-primary" type="button" onClick={() => count.value++}>Increment</button>
            <p class="example-status">Count: {count.value}</p>
        </form>
    );
}, { props: ["initial"] });

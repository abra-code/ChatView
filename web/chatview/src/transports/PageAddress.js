// The address that a relative one of a transport belongs to ("/v1"), and that tells what the browser lets the page do. In
// a worker, which has no document, it is the address of the worker's script. In Node, which has neither, it is the own
// computer.

export const pageAddress = () => globalThis.document?.baseURI ?? globalThis.location?.href ?? "http://localhost/";

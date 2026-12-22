//
//  NativeWrapper.js
//  wwWallet
//
//  Created by Jens Utbult on 2024-12-13.
//

window.nativeWrapper = (function (nativeWrapper) {
    console.log("Initializing nativeWrapper");

    if (window === window.top) {
        const handlers = new Map();
        const channel = window.webkit.messageHandlers.__proximity__;
        let session;

        nativeWrapper.onProximityRequest = (name, handler) => {
            handlers.set(name, handler);
            return () => {
                if (handlers.get(name) === handler) handlers.delete(name);
            };
        };

        nativeWrapper.proximityStart = async ({ mode }) => {
            const id = crypto.randomUUID();
            session = id;
            try {
                const result = await channel.postMessage({ action: 'start', mode, session: id });
                if (session !== id) throw new Error('Proximity session ended');
                return result;
            } catch (error) {
                if (session === id) session = undefined;
                throw error;
            }
        };

        nativeWrapper.proximityStop = async () => {
            const id = session;
            session = undefined;
            if (id) await channel.postMessage({ action: 'stop', session: id });
        };

        nativeWrapper.__proximityRequest = async (id, name, payload) => {
            if (!session || id !== session) throw new Error('Proximity session ended');
            const handler = handlers.get(name);
            if (!handler && name !== 'step') throw new Error('No proximity handler');
            return (await handler?.(payload)) ?? null;
        };
    }

    // Fire-and-forget, matching the `startScanPhysicalId?(): void` contract in
    // wallet-frontend's NativeWrapperProvider.tsx (no Promise/return value expected,
    // unlike the bluetooth methods above). Mirrors Android's
    // WalletJsBridge.startScanPhysicalId -> PhotoIdMatchActivity kickoff.
    nativeWrapper['startScanPhysicalId'] = function () {
        console.log("NativeWrapper, startScanPhysicalId");

        window.webkit.messageHandlers.__startScanPhysicalId__.postMessage("")
        .catch(function (err) {
            console.log("startScanPhysicalId error: ", err);
        });
    };

    console.log("nativeWrapper initialized");

    return nativeWrapper;
})({});

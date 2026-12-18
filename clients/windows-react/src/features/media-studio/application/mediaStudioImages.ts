import {
  type MediaStudioTransientItem,
  type MediaStudioState,
  type StoreGet,
  type StoreSet,
  supportedImageSizes,
  mergeHistory,
  mergeTransient,
  authorizedHistoryReferences,
  uniqueHistoryReferences,
  historyReferenceKey,
  newUuid,
  errorMessage,
  tooManyReferencesMessage,
} from "./mediaStudioState";
import {
  beginReferenceRequest,
  beginGeneration,
  acceptsReferences,
  acceptsGeneration,
  referenceScope,
  applyReferenceImport,
  failReferenceRequest,
  discardLateReferences,
} from "./mediaStudioRequests";

export function imageActions(set: StoreSet, get: StoreGet) {
  return {
    setSelectedModel(modelId) {
      const state = get();
      if (state.isGenerating || !state.imageModels.some((model) => model.id === modelId)) return;
      set({ selectedModelId: modelId, generationErrorMessage: null });
    },

    setPrompt(prompt) {
      if (!get().isGenerating) set({ prompt, generationErrorMessage: null });
    },

    setSize(size) {
      if (!get().isGenerating && supportedImageSizes.some((candidate) => candidate === size)) {
        set({ size, generationErrorMessage: null });
      }
    },

    setCount(count) {
      if (!get().isGenerating && Number.isInteger(count) && count >= 1 && count <= 10) {
        set({ count, generationErrorMessage: null });
      }
    },

    async pickReferences(port) {
      const state = get();
      if (state.isGenerating || state.references.length >= 8) {
        if (state.references.length >= 8) set({ referenceErrorMessages: [tooManyReferencesMessage] });
        return;
      }
      const identity = beginReferenceRequest(get, set);
      if (!identity) return;
      try {
        const result = await port.pickReferenceImages(referenceScope(identity));
        if (!acceptsReferences(get(), identity)) {
          discardLateReferences(port, identity, result.references);
          return;
        }
        applyReferenceImport(result.references, result.errors, get, set);
      } catch (error) {
        failReferenceRequest(error, identity, get, set);
      }
    },

    async addHistoryReferences(port, assets) {
      const state = get();
      if (state.isGenerating || assets.length === 0) return;
      const authorized = authorizedHistoryReferences(state.history);
      const uniqueAssets = uniqueHistoryReferences(assets);
      if (
        uniqueAssets.length !== assets.length ||
        uniqueAssets.some((asset) => !authorized.has(historyReferenceKey(asset)))
      ) {
        set({ referenceErrorMessages: ["只能使用当前账号图片历史中的资源。"] });
        return;
      }
      if (state.references.length + uniqueAssets.length > 8) {
        set({ referenceErrorMessages: [tooManyReferencesMessage] });
        return;
      }
      const identity = beginReferenceRequest(get, set);
      if (!identity) return;
      try {
        const result = await port.stageHistoryReferences({
          ...referenceScope(identity),
          assets: uniqueAssets,
        });
        if (!acceptsReferences(get(), identity)) {
          discardLateReferences(port, identity, result.references);
          return;
        }
        applyReferenceImport(result.references, result.errors, get, set);
      } catch (error) {
        failReferenceRequest(error, identity, get, set);
      }
    },

    async removeReference(port, referenceId) {
      const state = get();
      if (state.isGenerating || !state.references.some((reference) => reference.id === referenceId)) return;
      const identity = beginReferenceRequest(get, set);
      if (!identity) return;
      try {
        await port.discardReferenceImages({ ...referenceScope(identity), referenceIds: [referenceId] });
        if (!acceptsReferences(get(), identity)) return;
        set({
          references: get().references.filter((reference) => reference.id !== referenceId),
          isImportingReferences: false,
          activeReferenceRequest: null,
          referenceErrorMessages: [],
        });
      } catch (error) {
        failReferenceRequest(error, identity, get, set);
      }
    },

    async generate(port) {
      const identity = beginGeneration(get, set);
      if (!identity) return;
      const state = get();
      const prompt = state.prompt.trim();
      const selectedModelId = state.selectedModelId!;
      const clientRequestId = newUuid();
      try {
        const outcome = await port.generateImage({
          ownerUserId: identity.ownerUserId,
          request: {
            presentationId: identity.presentationId,
            modelConfigId: selectedModelId,
            prompt,
            size: state.size === "auto" ? null : state.size,
            count: state.count,
            referenceImageIds: state.references.map((reference) => reference.id),
            clientRequestId,
          },
        });
        if (!acceptsGeneration(get(), identity)) return;
        if (outcome.status === "saved") {
          set({
            history: mergeHistory([outcome.item], get().history),
            transientItems: get().transientItems.filter((item) => item.id !== outcome.item.id),
            isGenerating: false,
            activeGenerationRequest: null,
            generationErrorMessage: null,
            persistenceWarning: null,
          });
        } else {
          const transient: MediaStudioTransientItem = {
            source: "generatedWithoutPersistence",
            id: outcome.result.id,
            prompt,
            modelName: outcome.result.modelName,
            createdAtUnixMs: outcome.result.createdAtUnixMs,
            images: outcome.result.images,
          };
          const warning = `图片已生成，但未能保存到本机：${outcome.persistenceErrorMessage}`;
          set({
            transientItems: mergeTransient([transient], get().transientItems),
            isGenerating: false,
            activeGenerationRequest: null,
            generationErrorMessage: warning,
            persistenceWarning: warning,
          });
        }
      } catch (error) {
        if (!acceptsGeneration(get(), identity)) return;
        set({
          isGenerating: false,
          activeGenerationRequest: null,
          generationErrorMessage: errorMessage(error, "图片生成失败。"),
        });
      }
    },

    dismissGenerationError() {
      set({ generationErrorMessage: null });
    },
    dismissHistoryFeedback() {
      set({ historyErrorMessage: null, persistenceWarning: null });
    },
    dismissReferenceErrors() {
      set({ referenceErrorMessages: [] });
    },
  } satisfies Pick<
    MediaStudioState,
    | "setSelectedModel"
    | "setPrompt"
    | "setSize"
    | "setCount"
    | "pickReferences"
    | "addHistoryReferences"
    | "removeReference"
    | "generate"
    | "dismissGenerationError"
    | "dismissHistoryFeedback"
    | "dismissReferenceErrors"
  >;
}

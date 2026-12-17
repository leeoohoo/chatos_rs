import ChatOSAPI
import ChatOSCore
import Combine
import Foundation

extension MediaStudioViewModel {
    func selectInputImage(from url: URL) {
        addInputImages(from: [url])
    }

    func addInputImages(from urls: [URL]) {
        guard let ownerID, !urls.isEmpty else { return }
        do {
            try imageReferenceUseCase.validateCapacity(
                currentCount: inputImages.count,
                requestedCount: urls.count
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        inputImagesTask?.cancel()
        let token = imageReferenceState.begin(
            ownerUserID: ownerID,
            accountSessionID: sessionID,
            source: .localFiles
        )
        let useCase = imageReferenceUseCase
        let current = inputImages
        errorMessage = nil
        isLoadingInputImages = true
        inputImagesTask = Task { [weak self] in
            let result: Result<[ImageGenerationInputImage], Error>
            do {
                result = .success(try await useCase.importLocalFiles(urls, current: current))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }
            self?.finishImageReferenceImport(result, token: token)
        }
    }

    func addGeneratedImagesAsReferences(_ assets: [GeneratedMediaAsset]) {
        guard let ownerID, !assets.isEmpty,
              assets.allSatisfy({ asset in history.contains { $0.images.contains(asset) } }) else { return }
        do {
            try imageReferenceUseCase.validateCapacity(
                currentCount: inputImages.count,
                requestedCount: assets.count
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        inputImagesTask?.cancel()
        let token = imageReferenceState.begin(
            ownerUserID: ownerID,
            accountSessionID: sessionID,
            source: .generatedHistory
        )
        let useCase = imageReferenceUseCase
        let current = inputImages
        let authorizedHistory = history
        errorMessage = nil
        isLoadingInputImages = true
        inputImagesTask = Task { [weak self] in
            let result: Result<[ImageGenerationInputImage], Error>
            do {
                result = .success(try await useCase.importGeneratedAssets(
                    assets,
                    authorizedBy: authorizedHistory,
                    current: current
                ))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled else { return }
            self?.finishImageReferenceImport(result, token: token)
        }
    }

    private func finishImageReferenceImport(
        _ result: Result<[ImageGenerationInputImage], Error>,
        token: MediaStudioImageReferenceToken
    ) {
        guard imageReferenceState.accepts(
            token,
            ownerUserID: ownerID,
            accountSessionID: sessionID
        ) else {
            if case let .success(images) = result {
                for image in images where !inputImages.contains(image) {
                    inputArtifacts.removeIfManaged(image.fileURL)
                }
            }
            return
        }
        switch result {
        case let .success(images): inputImages = images
        case let .failure(error): errorMessage = error.localizedDescription
        }
        guard imageReferenceState.finish(token) else { return }
        isLoadingInputImages = false
        inputImagesTask = nil
    }

    func removeInputImage() {
        guard !isGenerating else { return }
        imageReferenceState.reset()
        inputImagesTask?.cancel()
        inputImagesTask = nil
        isLoadingInputImages = false
        let fileURLs = inputImages.compactMap(\.fileURL)
        inputImages = []
        for fileURL in fileURLs { inputArtifacts.removeIfManaged(fileURL) }
    }

    func removeInputImage(at index: Int) {
        guard inputImages.indices.contains(index), !isGenerating else { return }
        if isLoadingInputImages {
            imageReferenceState.reset()
            inputImagesTask?.cancel()
            inputImagesTask = nil
            isLoadingInputImages = false
        }
        let removed = inputImages.remove(at: index)
        inputArtifacts.removeIfManaged(removed.fileURL)
    }

    func selectVideoInputImage(from url: URL) {
        let artifacts = inputArtifacts
        loadVideoInputImage {
            try await artifacts.importImage(from: url)
        }
    }

    func useGeneratedImageForVideo(_ asset: GeneratedMediaAsset) {
        // A dismissed picker from a previous account must not import that account's media.
        guard ownerID != nil,
              history.contains(where: { $0.images.contains(asset) }),
              let url = asset.url,
              url.isFileURL else { return }
        section = .video
        let artifacts = inputArtifacts
        loadVideoInputImage {
            try await artifacts.importImage(
                from: url,
                name: "generated-\(asset.id).\(url.pathExtension)",
                mimeType: asset.mimeType
            )
        }
    }

    private func loadVideoInputImage(_ load: @escaping @Sendable () async throws -> ImageGenerationInputImage) {
        videoInputTask?.cancel()
        videoInputSelectionID = UUID()
        let selection = videoInputSelectionID
        errorMessage = nil
        isLoadingVideoInputImage = true
        let session = sessionID
        videoInputTask = Task { [weak self] in
            let result: Result<ImageGenerationInputImage, Error>
            do {
                result = .success(try await load())
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled,
                  let self,
                  self.sessionID == session,
                  self.videoInputSelectionID == selection else {
                if case let .success(image) = result {
                    self?.inputArtifacts.removeIfManaged(image.fileURL)
                }
                return
            }
            switch result {
            case let .success(image):
                let previousURL = self.videoInputImage?.fileURL
                self.videoInputImage = image
                self.inputArtifacts.removeIfManaged(previousURL)
            case let .failure(error): self.errorMessage = error.localizedDescription
            }
            self.isLoadingVideoInputImage = false
            self.videoInputTask = nil
        }
    }

    func removeVideoInputImage() {
        videoInputSelectionID = UUID()
        videoInputTask?.cancel()
        videoInputTask = nil
        isLoadingVideoInputImage = false
        let fileURL = videoInputImage?.fileURL
        videoInputImage = nil
        inputArtifacts.removeIfManaged(fileURL)
    }

    func selectVideoReferenceAudio(from url: URL) {
        videoAudioTask?.cancel()
        videoAudioSelectionID = UUID()
        let selection = videoAudioSelectionID
        let session = sessionID
        errorMessage = nil
        isLoadingVideoReferenceAudio = true
        let artifacts = inputArtifacts
        videoAudioTask = Task { [weak self] in
            let result: Result<VideoGenerationInputAudio, Error>
            do {
                result = .success(try await artifacts.importAudio(from: url))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled,
                  let self,
                  self.sessionID == session,
                  self.videoAudioSelectionID == selection else {
                if case let .success(audio) = result {
                    self?.inputArtifacts.removeIfManaged(audio.fileURL)
                }
                return
            }
            switch result {
            case let .success(audio):
                let previousURL = self.videoReferenceAudio?.fileURL
                self.videoReferenceAudio = audio
                self.inputArtifacts.removeIfManaged(previousURL)
            case let .failure(error): self.errorMessage = error.localizedDescription
            }
            self.isLoadingVideoReferenceAudio = false
            self.videoAudioTask = nil
        }
    }

    func removeVideoReferenceAudio() {
        videoAudioSelectionID = UUID()
        videoAudioTask?.cancel()
        videoAudioTask = nil
        isLoadingVideoReferenceAudio = false
        let fileURL = videoReferenceAudio?.fileURL
        videoReferenceAudio = nil
        inputArtifacts.removeIfManaged(fileURL)
    }

    func reportInputImageError(_ error: Error) {
        errorMessage = error.localizedDescription
    }
}

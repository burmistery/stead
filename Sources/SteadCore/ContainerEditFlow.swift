// SPDX-License-Identifier: GPL-2.0-only
// Copyright (C) 2026 Stead contributors

import Foundation
import OCIKit

/// Что нужно сделать при редактировании контейнера: подготовить новый образ
/// до снятия старого контейнера, затем пересоздать/сохранить запись.
public struct ContainerEditSnapshot: Equatable, Sendable {
    public var oldImage: String
    public var newImage: String
    public var imageAvailable: Bool
    public var dockerReady: Bool
    public var hasOldDockerContainer: Bool
    public var wasRunning: Bool

    public init(
        oldImage: String,
        newImage: String,
        imageAvailable: Bool,
        dockerReady: Bool,
        hasOldDockerContainer: Bool,
        wasRunning: Bool
    ) {
        self.oldImage = oldImage
        self.newImage = newImage
        self.imageAvailable = imageAvailable
        self.dockerReady = dockerReady
        self.hasOldDockerContainer = hasOldDockerContainer
        self.wasRunning = wasRunning
    }
}

public enum ContainerEditAction: Equatable, Sendable {
    /// Скачать/подготовить новый образ в Docker (ВМ запущена).
    case prepareImageInDocker
    /// Скачать новый образ на устройстве (OCI + containerd на images.img, ВМ выключена).
    case downloadImageOnPhone
    /// Снять старый контейнер и пересоздать в Docker.
    case replaceOldContainer
    /// Сохранить запись и отложить удаление старого контейнера до включения ВМ.
    case saveLocallyAndQueueDelete
    /// Просто сохранить запись (старый контейнер в Docker не снимается).
    case saveLocally
}

public enum ContainerEditFlow {
    public static func imageChanged(old: String, new: String) -> Bool {
        !ImageName.same(old, new)
    }

    public static func next(_ snapshot: ContainerEditSnapshot) -> ContainerEditAction {
        if imageChanged(old: snapshot.oldImage, new: snapshot.newImage), !snapshot.imageAvailable {
            return snapshot.dockerReady ? .prepareImageInDocker : .downloadImageOnPhone
        }
        if snapshot.hasOldDockerContainer {
            return snapshot.dockerReady ? .replaceOldContainer : .saveLocallyAndQueueDelete
        }
        return .saveLocally
    }

    /// Ошибка подготовки образа не должна снимать старый контейнер и менять
    /// локальную запись.
    public static func canApplyEdit(preparationSucceeded: Bool) -> Bool {
        preparationSucceeded
    }

    /// После пересоздания контейнер запускается, только если он работал до
    /// правки и образ подготовлен успешно.
    public static func shouldRestartAfterEdit(wasRunning: Bool, preparationSucceeded: Bool) -> Bool {
        wasRunning && preparationSucceeded
    }
}

import QtQuick
import QtQuick.Controls
import QtQuick.Dialogs
import QtQuick.Layouts

ApplicationWindow {
    id: window
    width: 1540
    height: 900
    minimumWidth: Math.max(1050, 60 + (axiomaCollapsed ? 36 : 850) + (aflCollapsed ? 36 : 620))
    minimumHeight: 650
    visible: true
    title: "Axioma MR Guard"
    color: "#f3f6fa"

    property string selectedUrl: ""
    property string selectedTitle: ""
    property bool axiomaCollapsed: false
    property bool aflCollapsed: false
    property real axiomaExpandedWidth: 850
    property real aflExpandedWidth: 620
    property string activeTable: "axioma"
    property var tableViewSnapshots: ({})
    property string contextAxiomaIid: ""
    property string contextAxiomaUrl: ""
    property string contextAxiomaTitle: ""
    property string contextAflUrl: ""
    property string contextAflSonarUrl: ""
    property string contextAflPipelineUrl: ""
    property string directorySettingKey: ""
    property var settingsValues: ({})
    function chooseDirectory(key) {
        directorySettingKey = key
        directoryPicker.currentFolder = backend.directoryUrl(String(settingsValues[key] || ""))
        directoryPicker.open()
    }
    property var settingsGroups: [
        [
            {key:"poll_interval",label:"Интервал опроса, сек"}, {key:"log_level",label:"Уровень журнала"}, {key:"database_path",label:"Файл базы состояния"},
            {key:"axioma_name",label:"Имя подключения"}, {key:"axioma_url",label:"Адрес GitLab Аксиомы"},
            {key:"axioma_project_id",label:"ID проекта Аксиомы"}, {key:"axioma_project_path",label:"Путь проекта GitLab"},
            {key:"audit_labels",label:"Метки запуска аудита (через запятую)"}, {key:"extension_label",label:"Метка расширения"},
            {key:"failure_label",label:"Метка при ошибке аудита"}, {key:"display_status_limit",label:"Показывать этапы до"},
            {key:"title_pattern",label:"Regex заголовка MR"}, {key:"title_error_message",label:"Подсказка при ошибке заголовка"},
            {key:"afl_enabled",label:"Включить связанный GitLab АФЛ",type:"bool"},
            {key:"afl_name",label:"Имя подключения АФЛ"}, {key:"afl_source_project_id",label:"ID исходного проекта Аксиомы для связи"}, {key:"afl_url",label:"Адрес GitLab АФЛ"},
            {key:"afl_project_id",label:"ID проекта АФЛ"}, {key:"afl_label",label:"Метка связи АФЛ"}
        ],
        [
            {key:"tracker_org_id",label:"ID организации"}, {key:"tracker_org_header",label:"Заголовок организации"},
            {key:"tracker_branch_field",label:"Поле ветки задачи"}, {key:"tracker_expected_status",label:"Целевой статус задачи"},
            {key:"tracker_atp_field",label:"Поле АТП"}, {key:"tracker_release_field",label:"Поле релиза"},
            {key:"tracker_release_pattern",label:"Regex номера релиза"},
            {key:"tracker_auto_atp",label:"Автоматически проставлять АТП",type:"bool"},
            {key:"tracker_auto_release",label:"Автоматически проставлять релиз после merge в АФЛ",type:"bool"}
        ],
        [
            {key:"check_mr_title",label:"Проверка заголовка MR",type:"bool"}, {key:"check_branch_name",label:"Проверка имени ветки",type:"bool"},
            {key:"check_milestone",label:"Проверка milestone",type:"bool"}, {key:"check_pipeline",label:"Проверка pipeline",type:"bool"},
            {key:"check_tested_after_change",label:"Проверка тестирования после изменений",type:"bool"}, {key:"check_sonar_gate",label:"Проверка Quality Gate Sonar",type:"bool"},
            {key:"check_sonar_issues",label:"Проверка замечаний Sonar",type:"bool"}, {key:"check_discussions",label:"Проверка обсуждений",type:"bool"},
            {key:"check_rebase",label:"Проверка необходимости rebase",type:"bool"}, {key:"check_squash",label:"Проверка squash",type:"bool"},
            {key:"check_tracker",label:"Проверка Yandex Tracker",type:"bool"}, {key:"notify_afl_stage3",label:"Звук при 3-м статусе АФЛ",type:"bool"},
            {key:"notify_afl_needs_attention",label:"Звук при необходимости внимания",type:"bool"}
        ],
        [
            {key:"runner_project_root",label:"Папка EDT-проекта",type:"directory"}, {key:"runner_edt_project",label:"Имя проекта в EDT"},
            {key:"runner_mcp_url",label:"Локальный адрес EDT MCP"}, {key:"runner_report_root",label:"Каталог отчётов",type:"directory"}
        ],
        [
            {key:"secret_GITLAB_AXIOMA_API_TOKEN",label:"Токен GitLab Аксиомы",type:"secret",status:"secret_GITLAB_AXIOMA_API_TOKEN_set"},
            {key:"secret_GITLAB_TOKEN",label:"Токен GitLab заказчика",type:"secret",status:"secret_GITLAB_TOKEN_set"},
            {key:"secret_SONARQUBE_API_TOKEN",label:"Токен SonarQube",type:"secret",status:"secret_SONARQUBE_API_TOKEN_set"},
            {key:"secret_YANDEX_TRACKER_TOKEN",label:"Токен Yandex Tracker",type:"secret",status:"secret_YANDEX_TRACKER_TOKEN_set"}
        ]
    ]

    function captureTablePosition(side) {
        const list = side === "axioma" ? mrList : aflList
        let anchorIndex = list.indexAt(1, 1)
        if (anchorIndex < 0)
            anchorIndex = list.currentIndex
        const anchorItem = anchorIndex >= 0 ? list.itemAtIndex(anchorIndex) : null
        tableViewSnapshots[side] = {
            selectedIid: list.currentIndex >= 0 ? backend.visibleIidAt(side, list.currentIndex) : "",
            anchorIid: anchorIndex >= 0 ? backend.visibleIidAt(side, anchorIndex) : "",
            anchorOffset: anchorItem ? anchorItem.y - list.contentY : 0
        }
    }

    function restoreTablePosition(side) {
        const snapshot = tableViewSnapshots[side]
        if (!snapshot)
            return
        Qt.callLater(function() {
            const list = side === "axioma" ? mrList : aflList
            const selectedIndex = snapshot.selectedIid.length > 0
                    ? backend.visibleIndexByIid(side, snapshot.selectedIid) : -1
            const anchorIndex = snapshot.anchorIid.length > 0
                    ? backend.visibleIndexByIid(side, snapshot.anchorIid) : -1
            list.currentIndex = selectedIndex
            if (anchorIndex >= 0) {
                list.positionViewAtIndex(anchorIndex, ListView.Beginning)
                const anchorItem = list.itemAtIndex(anchorIndex)
                if (anchorItem)
                    list.contentY = Math.max(0, anchorItem.y - snapshot.anchorOffset)
            } else if (selectedIndex >= 0) {
                list.positionViewAtIndex(selectedIndex, ListView.Contain)
            }
        })
    }

    function moveSelection(list, delta) {
        if (list.count <= 0)
            return
        const next = Math.max(0, Math.min(list.count - 1, (list.currentIndex < 0 ? 0 : list.currentIndex) + delta))
        list.currentIndex = next
        list.positionViewAtIndex(next, ListView.Contain)
    }

    function switchTable(fromAxioma) {
        const sourceList = fromAxioma ? mrList : aflList
        const targetList = fromAxioma ? aflList : mrList
        let targetIndex = Math.min(Math.max(0, sourceList.currentIndex), targetList.count - 1)
        const linkedIndex = sourceList.currentIndex >= 0
                ? backend.linkedCounterpartIndex(fromAxioma ? "axioma" : "afl", sourceList.currentIndex)
                : -1
        if (linkedIndex >= 0)
            targetIndex = linkedIndex
        activeTable = fromAxioma ? "afl" : "axioma"
        sourceList.currentIndex = -1
        targetList.forceActiveFocus()
        if (targetList.count > 0) {
            targetList.currentIndex = targetIndex
            targetList.positionViewAtIndex(targetIndex, ListView.Contain)
        }
    }

    function handleTableKey(side, event) {
        if (event.key === Qt.Key_Up) {
            moveSelection(side === "axioma" ? mrList : aflList, -1)
            event.accepted = true
        } else if (event.key === Qt.Key_Down) {
            moveSelection(side === "axioma" ? mrList : aflList, 1)
            event.accepted = true
        } else if (event.key === Qt.Key_Right && side === "axioma") {
            switchTable(true)
            event.accepted = true
        } else if (event.key === Qt.Key_Left && side === "afl") {
            switchTable(false)
            event.accepted = true
        }
    }

    Connections {
        target: mrModel
        function onModelAboutToBeReset() { window.captureTablePosition("axioma") }
        function onModelReset() { window.restoreTablePosition("axioma") }
    }

    Connections {
        target: aflModel
        function onModelAboutToBeReset() { window.captureTablePosition("afl") }
        function onModelReset() { window.restoreTablePosition("afl") }
    }

    Menu {
        id: axiomaContextMenu
        MenuItem { text: "Скопировать ссылку на MR"; onTriggered: backend.copyMrLink("axioma", window.contextAxiomaUrl) }
        MenuItem { text: "Открыть все задачи в Yandex Tracker"; onTriggered: backend.openTrackerTasks(window.contextAxiomaIid) }
        MenuItem { text: "Обновить метки MR (статус 7)"; onTriggered: backend.updateMrTrackerMetadata(window.contextAxiomaIid) }
        MenuSeparator {}
        MenuItem {
            text: "Запустить ревью"
            enabled: !backend.runnerRunning
            onTriggered: backend.runReview(window.contextAxiomaUrl, window.contextAxiomaTitle)
        }
    }

    Menu {
        id: aflContextMenu
        MenuItem { text: "Скопировать ссылку на MR"; onTriggered: backend.copyMrLink("afl", window.contextAflUrl) }
        MenuItem {
            text: "Открыть замечания SonarQube"
            visible: window.contextAflSonarUrl.length > 0
            onTriggered: backend.openUrl(window.contextAflSonarUrl)
        }
        MenuItem {
            text: "Открыть pipeline"
            visible: window.contextAflPipelineUrl.length > 0
            onTriggered: backend.openUrl(window.contextAflPipelineUrl)
        }
    }

    Popup {
        id: stateFilterPopup
        parent: stateFilterButton
        x: 0
        y: stateFilterButton.height
        width: stateFilterButton.width
        height: Math.min(stateFilterList.contentHeight + 12, 180)
        padding: 6
        background: Rectangle { radius: 5; color: "white"; border.color: "#cbd3de" }
        contentItem: ListView {
            id: stateFilterList
            clip: true
            implicitHeight: contentHeight
            model: ["Все состояния", "Открыт", "Объединён", "Закрыт"]
            delegate: CheckDelegate {
                required property string modelData
                width: Math.max(0, stateFilterList.width - 20)
                text: modelData
                checked: modelData === "Все состояния"
                        ? mrModel.stateFilterValues.length === 0
                        : mrModel.stateFilterValues.indexOf(modelData) >= 0
                onToggled: mrModel.toggleStateFilter(modelData)
            }
            ScrollBar.vertical: ScrollBar { }
        }
    }

    Popup {
        id: stageFilterPopup
        parent: stageFilterButton
        x: 0
        y: stageFilterButton.height
        width: stageFilterButton.width
        height: Math.min(stageFilterList.contentHeight + 12, 300)
        padding: 6
        background: Rectangle { radius: 5; color: "white"; border.color: "#cbd3de" }
        contentItem: ListView {
            id: stageFilterList
            clip: true
            implicitHeight: contentHeight
            model: backend.stageOptions
            delegate: CheckDelegate {
                id: stageChoice
                required property string label
                required property string markerColor
                width: Math.max(0, stageFilterList.width - 20)
                text: label
                checked: label === "Все этапы"
                        ? mrModel.stageFilterValues.length === 0
                        : mrModel.stageFilterValues.indexOf(label) >= 0
                onToggled: mrModel.toggleStageFilter(label)
                background: Rectangle {
                    color: stageChoice.down ? "#e8edf4" : "transparent"
                    Rectangle { anchors.left: parent.left; anchors.top: parent.top; anchors.bottom: parent.bottom; width: 4; color: markerColor }
                }
            }
            ScrollBar.vertical: ScrollBar { }
        }
    }

    Popup {
        id: authorFilterPopup
        parent: authorFilterButton
        width: Math.min(420, window.width - 24)
        x: authorFilterButton.width - width
        y: authorFilterButton.height
        height: Math.min(authorFilterList.contentHeight + 12, 300)
        padding: 6
        background: Rectangle { radius: 5; color: "white"; border.color: "#cbd3de" }
        contentItem: ListView {
            id: authorFilterList
            clip: true
            implicitHeight: contentHeight
            model: backend.authorOptions
            delegate: CheckDelegate {
                required property string modelData
                width: Math.max(0, authorFilterList.width - 20)
                text: modelData
                checked: modelData === "Все авторы"
                        ? mrModel.authorFilterValues.length === 0
                        : mrModel.authorFilterValues.indexOf(modelData) >= 0
                ToolTip.text: modelData
                ToolTip.visible: hovered
                onToggled: mrModel.toggleAuthorFilter(modelData)
            }
            ScrollBar.vertical: ScrollBar { }
        }
    }

    function collapseAxioma() {
        if (window.aflCollapsed)
            return
        window.axiomaExpandedWidth = axiomaPanel.width
        window.axiomaCollapsed = true
        aflPanel.SplitView.fillWidth = true
    }

    function expandAxioma() {
        window.axiomaCollapsed = false
        axiomaPanel.SplitView.minimumWidth = 500
        axiomaPanel.SplitView.maximumWidth = 3000
        axiomaPanel.SplitView.preferredWidth = window.axiomaExpandedWidth
        axiomaPanel.SplitView.fillWidth = false
        aflPanel.SplitView.fillWidth = true
        Qt.callLater(function() {
            tablesSplit.setSizes([window.axiomaExpandedWidth, Math.max(0, tablesSplit.width - window.axiomaExpandedWidth - 12)])
        })
    }

    function collapseAfl() {
        if (window.axiomaCollapsed)
            return
        window.axiomaExpandedWidth = axiomaPanel.width
        window.aflExpandedWidth = aflPanel.width
        window.aflCollapsed = true
        axiomaPanel.SplitView.fillWidth = true
    }

    function expandAfl() {
        window.aflCollapsed = false
        aflPanel.SplitView.minimumWidth = 400
        aflPanel.SplitView.maximumWidth = 3000
        aflPanel.SplitView.preferredWidth = window.aflExpandedWidth
        aflPanel.SplitView.fillWidth = true
        axiomaPanel.SplitView.preferredWidth = window.axiomaExpandedWidth
        axiomaPanel.SplitView.fillWidth = false
        Qt.callLater(function() {
            tablesSplit.setSizes([window.axiomaExpandedWidth, Math.max(0, tablesSplit.width - window.axiomaExpandedWidth - 12)])
        })
    }

    header: Rectangle {
        implicitHeight: 78
        color: "#17263d"
        RowLayout {
            anchors.fill: parent
            anchors.leftMargin: 24
            anchors.rightMargin: 22
            spacing: 16
            ColumnLayout {
                spacing: 2
                Label { text: "Axioma MR Guard"; color: "white"; font.pixelSize: 21; font.bold: true }
                Label { text: "Мониторинг и предаудит merge request"; color: "#b8c5d8"; font.pixelSize: 12 }
            }
            Item { Layout.fillWidth: true }
            Rectangle {
                radius: 15
                color: backend.status === "Актуально" ? "#245b48" : backend.status.indexOf("ошиб") >= 0 ? "#743b43" : "#33445d"
                implicitWidth: statusLabel.implicitWidth + 26
                implicitHeight: 34
                Label { id: statusLabel; anchors.centerIn: parent; text: backend.status.toUpperCase(); color: "white"; font.pixelSize: 11; font.bold: true }
            }
            Button { text: "▶  Запустить"; onClicked: backend.startPolling() }
            Button { text: "■  Остановить"; onClicked: backend.stopPolling() }
            Button { text: "↻  Обновить"; highlighted: true; onClicked: backend.refresh() }
            Button {
                text: updateManager.buttonText
                enabled: updateManager.buttonEnabled && !backend.runnerRunning
                highlighted: updateManager.updateAvailable
                onClicked: updateManager.updateAvailable ? updateManager.applyUpdate() : updateManager.checkNow()
            }
            Button { text: "⚙  Настройки"; onClicked: { window.settingsValues = backend.loadSettings(); settingsDialog.open() } }
            Button { text: "Среда"; onClicked: environmentDialog.open() }
        }
    }

    ColumnLayout {
        anchors.fill: parent
        anchors.margins: 20
        anchors.bottomMargin: 8
        spacing: 14

        Rectangle {
            Layout.fillWidth: true
            implicitHeight: 58
            radius: 10
            color: "white"
            border.color: "#e1e7ef"
            RowLayout {
                anchors.fill: parent
                anchors.leftMargin: 14
                anchors.rightMargin: 14
                spacing: 12
                TextField {
                    id: search
                    Layout.fillWidth: true
                    placeholderText: "Поиск по заголовку MR, номеру задачи, автору или ветке…"
                    selectByMouse: true
                    onTextChanged: mrModel.setSearch(text)
                    background: Rectangle { radius: 7; color: "#f8fafc"; border.color: search.activeFocus ? "#5278b9" : "#d8e0ea" }
                }
                Label { text: "Состояние"; color: "#536177"; font.pixelSize: 12 }
                Button {
                    id: stateFilterButton
                    implicitWidth: 155
                    text: mrModel.stateFilterSummary
                    onClicked: stateFilterPopup.open()
                }
                Label { text: "Этап"; color: "#536177"; font.pixelSize: 12 }
                Button {
                    id: stageFilterButton
                    implicitWidth: 210
                    text: mrModel.stageFilterSummary
                    onClicked: stageFilterPopup.open()
                }
                Label { text: "Автор"; color: "#536177"; font.pixelSize: 12 }
                Button {
                    id: authorFilterButton
                    implicitWidth: 175
                    text: mrModel.authorFilterSummary
                    onClicked: authorFilterPopup.open()
                }
                Label { text: backend.count + " MR"; color: "#526176"; font.bold: true; font.pixelSize: 13 }
            }
        }

        SplitView {
            id: tablesSplit
            objectName: "tablesSplit"
            Layout.fillWidth: true
            Layout.fillHeight: true
            orientation: Qt.Horizontal

            handle: Rectangle {
                objectName: "splitHandle"
                implicitWidth: 12
                implicitHeight: 100
                color: "transparent"
                Rectangle {
                    anchors.centerIn: parent
                    width: 1
                    height: parent.height
                    color: "#cbd3de"
                }
            }

            Rectangle {
                id: axiomaPanel
                objectName: "axiomaPanel"
                visible: !window.axiomaCollapsed
                SplitView.preferredWidth: 850
                SplitView.minimumWidth: 500
                SplitView.maximumWidth: 3000
                SplitView.fillWidth: false
                implicitHeight: 300
                radius: 10; color: "white"; border.color: "#e1e7ef"
                ColumnLayout {
                    anchors.fill: parent; anchors.margins: 9; spacing: 4
                    RowLayout {
                        Layout.fillWidth: true
                        Label { Layout.fillWidth: true; text: "Аксиома"; font.bold: true; color: "#263951" }
                    }
                    Rectangle {
                        Layout.fillWidth: true; height: 34; color: "#edf1f6"; radius: 4
                        Row {
                            anchors.fill: parent; anchors.leftMargin: 6; spacing: 3
                            Label { width: parent.width * 0.17; text: "Группа" + (mrModel.sortColumn === "category" ? (mrModel.sortDescending ? " ▼" : " ▲") : ""); font.bold: true; color: "#526176"; MouseArea { anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onClicked: mrModel.sortBy("category") } }
                            Label { width: parent.width * 0.20; text: "Метки" + (mrModel.sortColumn === "labels" ? (mrModel.sortDescending ? " ▼" : " ▲") : ""); font.bold: true; color: "#526176"; MouseArea { anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onClicked: mrModel.sortBy("labels") } }
                            Label { width: parent.width * 0.10; text: "Состояние" + (mrModel.sortColumn === "gitlabState" ? (mrModel.sortDescending ? " ▼" : " ▲") : ""); font.bold: true; color: "#526176"; MouseArea { anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onClicked: mrModel.sortBy("gitlabState") } }
                            Label { width: parent.width * 0.20; text: "Автор MR" + (mrModel.sortColumn === "author" ? (mrModel.sortDescending ? " ▼" : " ▲") : ""); font.bold: true; color: "#526176"; MouseArea { anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onClicked: mrModel.sortBy("author") } }
                            Label { width: parent.width * 0.33; text: "Заголовок MR" + (mrModel.sortColumn === "title" ? (mrModel.sortDescending ? " ▼" : " ▲") : ""); font.bold: true; color: "#526176"; MouseArea { anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onClicked: mrModel.sortBy("title") } }
                        }
                    }
                    ListView {
                        id: mrList; objectName: "mrList"; Layout.fillWidth: true; Layout.fillHeight: true; clip: true; model: mrModel; currentIndex: -1
                        activeFocusOnTab: true
                        onActiveFocusChanged: if (activeFocus) window.activeTable = "axioma"
                        onCurrentIndexChanged: {
                            if (currentIndex >= 0) {
                                window.activeTable = "axioma"
                                aflList.currentIndex = -1
                                backend.selectAxioma(currentIndex)
                            }
                        }
                        Keys.onPressed: function(event) { window.handleTableKey("axioma", event) }
                        ScrollBar.vertical: ScrollBar {}
                        delegate: Rectangle {
                            objectName: "mrDelegate"
                            required property string iid
                            required property string title
                            required property string author
                            required property string category
                            required property string labels
                            required property string gitlabState
                            required property string url
                            required property string rowColor
                            required property string textColor
                            required property string ownLabelColor
                            required property bool linked
                            required property bool doubtfulLink
                            required property int index
                            width: mrList.width; height: 43
                            color: index === mrList.currentIndex ? "#dce8f7" : rowColor
                            MouseArea {
                                anchors.fill: parent
                                acceptedButtons: Qt.LeftButton | Qt.RightButton
                                onPressed: function(mouse) {
                                    mrList.forceActiveFocus()
                                    mrList.currentIndex = index
                                    backend.selectAxioma(index)
                                    if (mouse.button === Qt.RightButton) {
                                        window.contextAxiomaIid = iid
                                        window.contextAxiomaUrl = url
                                        window.contextAxiomaTitle = iid + " · " + title
                                        axiomaContextMenu.popup()
                                    }
                                }
                                onClicked: if (mouse.button === Qt.LeftButton) mrList.currentIndex = index
                                onDoubleClicked: if (mouse.button === Qt.LeftButton) backend.openUrl(url)
                            }
                            Rectangle { anchors.left: parent.left; anchors.top: parent.top; anchors.bottom: parent.bottom; width: 4; color: ownLabelColor; visible: ownLabelColor.length > 0 }
                            Rectangle { x: ownLabelColor.length > 0 ? 4 : 0; anchors.top: parent.top; anchors.bottom: parent.bottom; width: 3; color: doubtfulLink ? "#a27d34" : "#5b9070"; visible: linked }
                            Rectangle { anchors.left: parent.left; anchors.right: parent.right; anchors.bottom: parent.bottom; height: 1; color: "#e9edf2" }
                            Row {
                                anchors.fill: parent; anchors.leftMargin: 6; spacing: 3
                                Label { width: parent.width * 0.17; text: category; color: textColor; elide: Text.ElideRight; verticalAlignment: Text.AlignVCenter }
                                Label { width: parent.width * 0.20; text: labels; color: textColor; elide: Text.ElideRight; verticalAlignment: Text.AlignVCenter; ToolTip.text: labels; ToolTip.visible: axiomaLabelsMouse.containsMouse; MouseArea { id: axiomaLabelsMouse; anchors.fill: parent; acceptedButtons: Qt.NoButton; hoverEnabled: true } }
                                Label { width: parent.width * 0.10; text: gitlabState; color: textColor; elide: Text.ElideRight; verticalAlignment: Text.AlignVCenter }
                                Label { width: parent.width * 0.20; text: author; color: textColor; elide: Text.ElideRight; verticalAlignment: Text.AlignVCenter; ToolTip.text: author; ToolTip.visible: authorMouse.containsMouse; MouseArea { id: authorMouse; anchors.fill: parent; acceptedButtons: Qt.NoButton; hoverEnabled: true } }
                                Label {
                                    width: parent.width * 0.33; text: (doubtfulLink ? "? " : (linked ? "↔ " : "")) + title; color: "#1769aa"; font.underline: titleMouse.containsMouse; elide: Text.ElideRight; verticalAlignment: Text.AlignVCenter
                                    ToolTip.text: title; ToolTip.visible: titleMouse.containsMouse
                                    MouseArea { id: titleMouse; anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onPressed: { mrList.forceActiveFocus(); mrList.currentIndex = index; backend.selectAxioma(index) } onClicked: backend.openUrl(url) }
                                }
                            }
                        }
                        Label { anchors.centerIn: parent; visible: mrList.count === 0; text: "MR Аксиомы не загружены"; color: "#8792a2" }
                    }
                    RowLayout {
                        Layout.fillWidth: true
                        Label { Layout.fillWidth: true; text: backend.detail; color: backend.status === "Есть ошибки" ? "#a23b43" : "#738096"; elide: Text.ElideRight; ToolTip.visible: detailMouse.containsMouse; ToolTip.text: backend.detail; MouseArea { id: detailMouse; anchors.fill: parent; hoverEnabled: true } }
                        Button { text: "Открыть MR"; enabled: mrList.currentIndex >= 0; onClicked: { const item = mrModel.row(mrList.currentIndex); if (item) backend.openUrl(item.url) } }
                        Button { text: "Ревью выбранного"; enabled: mrList.currentIndex >= 0 && !backend.runnerRunning; onClicked: { const item = mrModel.row(mrList.currentIndex); if (item) { window.selectedUrl = item.url; window.selectedTitle = item.iid + " · " + item.title; reviewConfirm.open() } } }
                    }
                }
            }

            Rectangle {
                id: aflPanel
                objectName: "aflPanel"
                visible: !window.aflCollapsed
                SplitView.preferredWidth: 620
                SplitView.minimumWidth: 400
                SplitView.maximumWidth: 3000
                SplitView.fillWidth: true
                implicitHeight: 300
                radius: 10; color: "white"; border.color: "#e1e7ef"
                ColumnLayout {
                    anchors.fill: parent; anchors.margins: 9; spacing: 4
                    RowLayout {
                        Layout.fillWidth: true
                        Label { Layout.fillWidth: true; text: "АФЛ · ФН КАЗ"; font.bold: true; color: "#263951" }
                    }
                    Rectangle {
                        Layout.fillWidth: true; height: 34; color: "#edf1f6"; radius: 4
                        Row {
                            anchors.fill: parent; anchors.leftMargin: 6; spacing: 3
                            Label { width: parent.width * 0.08; text: "MR" + (aflModel.sortColumn === "iid" ? (aflModel.sortDescending ? " ▼" : " ▲") : ""); font.bold: true; color: "#526176"; MouseArea { anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onClicked: aflModel.sortBy("iid") } }
                            Label { width: parent.width * 0.18; text: "Ветка АФЛ" + (aflModel.sortColumn === "branch" ? (aflModel.sortDescending ? " ▼" : " ▲") : ""); font.bold: true; color: "#526176"; MouseArea { anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onClicked: aflModel.sortBy("branch") } }
                            Label { width: parent.width * 0.16; text: "Pipeline" + (aflModel.sortColumn === "pipeline" ? (aflModel.sortDescending ? " ▼" : " ▲") : ""); font.bold: true; color: "#526176"; MouseArea { anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onClicked: aflModel.sortBy("pipeline") } }
                            Label { width: parent.width * 0.12; text: "Sonar" + (aflModel.sortColumn === "sonar" ? (aflModel.sortDescending ? " ▼" : " ▲") : ""); font.bold: true; color: "#526176"; MouseArea { anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onClicked: aflModel.sortBy("sonar") } }
                            Label { width: parent.width * 0.24; text: "Заголовок MR АФЛ" + (aflModel.sortColumn === "title" ? (aflModel.sortDescending ? " ▼" : " ▲") : ""); font.bold: true; color: "#526176"; MouseArea { anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onClicked: aflModel.sortBy("title") } }
                            Label { width: parent.width * 0.14; text: "Метки" + (aflModel.sortColumn === "labels" ? (aflModel.sortDescending ? " ▼" : " ▲") : ""); font.bold: true; color: "#526176"; MouseArea { anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onClicked: aflModel.sortBy("labels") } }
                            Label { width: parent.width * 0.08; text: "Состояние" + (aflModel.sortColumn === "gitlabState" ? (aflModel.sortDescending ? " ▼" : " ▲") : ""); font.bold: true; color: "#526176"; MouseArea { anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onClicked: aflModel.sortBy("gitlabState") } }
                        }
                    }
                    ListView {
                        id: aflList; objectName: "aflList"; Layout.fillWidth: true; Layout.fillHeight: true; clip: true; model: aflModel; currentIndex: -1
                        activeFocusOnTab: true
                        onActiveFocusChanged: if (activeFocus) window.activeTable = "afl"
                        onCurrentIndexChanged: {
                            if (currentIndex >= 0) {
                                window.activeTable = "afl"
                                mrList.currentIndex = -1
                                backend.selectAfl(currentIndex)
                            }
                        }
                        Keys.onPressed: function(event) { window.handleTableKey("afl", event) }
                        ScrollBar.vertical: ScrollBar {}
                        delegate: Rectangle {
                            objectName: "aflDelegate"
                            required property string iid
                            required property string branch
                            required property string pipeline
                            required property string pipelineUrl
                            required property string sonar
                            required property string sonarUrl
                            required property string labels
                            required property string gitlabState
                            required property string title
                            required property string url
                            required property string rowColor
                            required property string textColor
                            required property string ownLabelColor
                            required property string pipelineColor
                            required property string sonarColor
                            required property bool linked
                            required property bool doubtfulLink
                            required property int index
                            width: aflList.width; height: 43
                            color: index === aflList.currentIndex ? "#dce8f7" : rowColor
                            MouseArea {
                                anchors.fill: parent
                                acceptedButtons: Qt.LeftButton | Qt.RightButton
                                onPressed: function(mouse) {
                                    aflList.forceActiveFocus()
                                    aflList.currentIndex = index
                                    backend.selectAfl(index)
                                    if (mouse.button === Qt.RightButton) {
                                        window.contextAflUrl = url
                                        window.contextAflSonarUrl = sonarUrl
                                        window.contextAflPipelineUrl = pipelineUrl
                                        aflContextMenu.popup()
                                    }
                                }
                                onClicked: if (mouse.button === Qt.LeftButton) aflList.currentIndex = index
                                onDoubleClicked: if (mouse.button === Qt.LeftButton) backend.openUrl(url)
                            }
                            Rectangle { anchors.left: parent.left; anchors.top: parent.top; anchors.bottom: parent.bottom; width: 4; color: ownLabelColor; visible: ownLabelColor.length > 0 }
                            Rectangle { x: ownLabelColor.length > 0 ? 4 : 0; anchors.top: parent.top; anchors.bottom: parent.bottom; width: 3; color: doubtfulLink ? "#a27d34" : "#5b9070"; visible: linked }
                            Rectangle { anchors.left: parent.left; anchors.right: parent.right; anchors.bottom: parent.bottom; height: 1; color: "#e9edf2" }
                            Row {
                                anchors.fill: parent; anchors.leftMargin: 6; spacing: 3
                                Label {
                                    width: parent.width * 0.08; text: (doubtfulLink ? "? " : (linked ? "↔ " : "")) + iid; color: "#1769aa"; font.underline: iidMouse.containsMouse; elide: Text.ElideRight; verticalAlignment: Text.AlignVCenter
                                    MouseArea { id: iidMouse; anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onPressed: { aflList.forceActiveFocus(); aflList.currentIndex = index; backend.selectAfl(index) } onClicked: backend.openUrl(url) }
                                }
                                Label { width: parent.width * 0.18; text: branch; color: textColor; elide: Text.ElideRight; verticalAlignment: Text.AlignVCenter; ToolTip.text: branch; ToolTip.visible: branchMouse.containsMouse; MouseArea { id: branchMouse; anchors.fill: parent; acceptedButtons: Qt.NoButton; hoverEnabled: true } }
                                Label { width: parent.width * 0.16; text: pipeline; color: pipelineColor; elide: Text.ElideRight; verticalAlignment: Text.AlignVCenter }
                                Label {
                                    width: parent.width * 0.12; text: sonar; color: sonarUrl.length ? sonarColor : "#8a93a0"; font.underline: sonarMouse.containsMouse && sonarUrl.length > 0; elide: Text.ElideRight; verticalAlignment: Text.AlignVCenter
                                    ToolTip.text: sonarUrl.length ? "Открыть замечания SonarQube" : (sonar === "—" ? "Для MR не настроена ссылка на SonarQube" : sonar); ToolTip.visible: sonarMouse.containsMouse
                                    MouseArea { id: sonarMouse; anchors.fill: parent; hoverEnabled: true; enabled: sonarUrl.length > 0; cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor; onPressed: { aflList.forceActiveFocus(); aflList.currentIndex = index; backend.selectAfl(index) } onClicked: backend.openUrl(sonarUrl) }
                                }
                                Label {
                                    width: parent.width * 0.24; text: (doubtfulLink ? "? " : (linked ? "↔ " : "")) + title; color: "#1769aa"; font.underline: titleMouseAfl.containsMouse; elide: Text.ElideRight; verticalAlignment: Text.AlignVCenter
                                    ToolTip.text: title; ToolTip.visible: titleMouseAfl.containsMouse
                                    MouseArea { id: titleMouseAfl; anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onPressed: { aflList.forceActiveFocus(); aflList.currentIndex = index; backend.selectAfl(index) } onClicked: backend.openUrl(url) }
                                }
                                Label { width: parent.width * 0.14; text: labels; color: textColor; elide: Text.ElideRight; verticalAlignment: Text.AlignVCenter; ToolTip.text: labels; ToolTip.visible: aflLabelsMouse.containsMouse; MouseArea { id: aflLabelsMouse; anchors.fill: parent; acceptedButtons: Qt.NoButton; hoverEnabled: true } }
                                Label { width: parent.width * 0.08; text: gitlabState; color: textColor; elide: Text.ElideRight; verticalAlignment: Text.AlignVCenter }
                            }
                        }
                        Label { anchors.centerIn: parent; visible: aflList.count === 0; text: "MR АФЛ не загружены"; color: "#8792a2" }
                    }
                    RowLayout {
                        Layout.fillWidth: true
                        Label { Layout.fillWidth: true; text: aflList.currentIndex >= 0 ? "Двойной щелчок открывает MR АФЛ" : "MR Аксиомы и АФЛ показаны раздельно"; color: "#738096"; elide: Text.ElideRight }
                        Button { text: "Открыть MR АФЛ"; enabled: aflList.currentIndex >= 0; onClicked: { const item = aflModel.row(aflList.currentIndex); if (item) backend.openUrl(item.url) } }
                    }
                }
            }

        }
        Label { Layout.fillWidth: true; text: backend.runnerStatus; color: backend.runnerError.length ? "#a23b43" : "#748197"; elide: Text.ElideRight; visible: backend.runnerStatus !== "Раннер не запускался"; MouseArea { anchors.fill: parent; onClicked: runnerDetails.open() } }
        Label {
            id: updateStatus
            Layout.fillWidth: true
            text: updateManager.statusText
            color: updateManager.updateAvailable ? "#986b12" : "#8993a1"
            elide: Text.ElideRight
            font.pixelSize: 11
            ToolTip.visible: updateHover.containsMouse
            ToolTip.text: updateManager.statusText
            MouseArea { id: updateHover; anchors.fill: parent; hoverEnabled: true }
        }
        ColumnLayout {
            Layout.fillWidth: true
            spacing: 3

        RowLayout {
            Layout.fillWidth: true
            Label { text: "Связи и зависимости"; color: "#738096"; font.pixelSize: 11 }
            Label {
                id: relationLabel
                Layout.fillWidth: true
                text: backend.relationText
                color: backend.relationUrl.length ? "#1769aa" : "#738096"
                font.pixelSize: 11
                font.underline: relationMouse.containsMouse && backend.relationUrl.length > 0
                elide: Text.ElideRight
                ToolTip.text: text
                ToolTip.visible: relationMouse.containsMouse
                MouseArea {
                    id: relationMouse
                    anchors.fill: parent
                    acceptedButtons: Qt.LeftButton
                    hoverEnabled: true
                    enabled: backend.relationUrl.length > 0
                    cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
                    onClicked: backend.openUrl(backend.relationUrl)
                }
            }
        }

        RowLayout {
            Layout.fillWidth: true
            Layout.preferredHeight: 24
            spacing: 6
            Label { Layout.preferredWidth: 130; text: "Метки выбранного MR"; color: "#738096"; font.pixelSize: 11; elide: Text.ElideRight }
            Flickable {
                id: selectedLabelsFlick
                Layout.fillWidth: true
                Layout.preferredHeight: 24
                contentWidth: selectedChipRow.implicitWidth
                contentHeight: height
                clip: true
                boundsBehavior: Flickable.StopAtBounds
                ScrollBar.horizontal: ScrollBar { policy: ScrollBar.AsNeeded }
                Row {
                    id: selectedChipRow
                    height: parent.height
                    spacing: 5
                    Repeater {
                        model: backend.selectedLabelStyles
                        delegate: Rectangle {
                            required property var modelData
                            width: selectedChip.implicitWidth + 14
                            height: 22
                            radius: 4
                            color: modelData.background
                            anchors.verticalCenter: parent.verticalCenter
                            Label { id: selectedChip; anchors.centerIn: parent; text: modelData.name; color: modelData.foreground; font.pixelSize: 10 }
                        }
                    }
                }
            }
            Label {
                Layout.preferredWidth: 160
                text: backend.relatedLabelCaption
                color: "#738096"
                font.pixelSize: 11
                elide: Text.ElideRight
                visible: backend.relatedLabelStyles.length > 0
            }
            Flickable {
                id: relatedLabelsFlick
                Layout.fillWidth: true
                Layout.minimumWidth: 0
                Layout.preferredHeight: 24
                contentWidth: linkedChipRow.implicitWidth
                contentHeight: height
                clip: true
                boundsBehavior: Flickable.StopAtBounds
                visible: backend.relatedLabelStyles.length > 0
                ScrollBar.horizontal: ScrollBar { policy: ScrollBar.AsNeeded }
                Row {
                    id: linkedChipRow
                    height: parent.height
                    spacing: 5
                    Repeater {
                        model: backend.relatedLabelStyles
                        delegate: Rectangle {
                            required property var modelData
                            width: linkedChip.implicitWidth + 14
                            height: 22
                            radius: 4
                            color: modelData.background
                            anchors.verticalCenter: parent.verticalCenter
                            Label { id: linkedChip; anchors.centerIn: parent; text: modelData.name; color: modelData.foreground; font.pixelSize: 10 }
                        }
                    }
                }
            }
        }
        }
    }

    Item {
        id: earOverlay
        objectName: "earOverlay"
        anchors.fill: parent
        z: 1000

        Item {
            id: axiomaToggleZone
            objectName: "axiomaToggleZone"
            width: 48
            height: 200
            x: tablesSplit.parent.x + tablesSplit.x
            y: tablesSplit.parent.y + tablesSplit.y + tablesSplit.height / 2 - height / 2
            HoverHandler { id: axiomaToggleHover }
            ToolButton {
                objectName: "axiomaToggleEar"
                anchors.centerIn: parent
                width: 38; height: 192
                visible: axiomaToggleHover.hovered && (window.axiomaCollapsed || !window.aflCollapsed)
                text: window.axiomaCollapsed ? "›" : "‹"
                font.pixelSize: 30
                background: Rectangle { radius: 8; color: parent.hovered ? "#e4edf9" : "#ffffff"; border.color: "#aebbd0" }
                ToolTip.text: window.axiomaCollapsed ? "Развернуть таблицу Аксиомы" : "Свернуть таблицу Аксиомы"
                onClicked: window.axiomaCollapsed ? window.expandAxioma() : window.collapseAxioma()
            }
        }

        Item {
            id: aflToggleZone
            objectName: "aflToggleZone"
            width: 48
            height: 200
            x: tablesSplit.parent.x + tablesSplit.x + tablesSplit.width - width
            y: tablesSplit.parent.y + tablesSplit.y + tablesSplit.height / 2 - height / 2
            HoverHandler { id: aflToggleHover }
            ToolButton {
                objectName: "aflToggleEar"
                anchors.centerIn: parent
                width: 38; height: 192
                visible: aflToggleHover.hovered && (window.aflCollapsed || !window.axiomaCollapsed)
                text: window.aflCollapsed ? "‹" : "›"
                font.pixelSize: 30
                background: Rectangle { radius: 8; color: parent.hovered ? "#e4edf9" : "#ffffff"; border.color: "#aebbd0" }
                ToolTip.text: window.aflCollapsed ? "Развернуть таблицу АФЛ" : "Свернуть таблицу АФЛ"
                onClicked: window.aflCollapsed ? window.expandAfl() : window.collapseAfl()
            }
        }
    }

    Component {
        id: textSettingEditor
        RowLayout {
            property var fieldData: ({})
            Layout.fillWidth: true
            Label { Layout.preferredWidth: 255; text: fieldData.label + (fieldData.type === "secret" && window.settingsValues[fieldData.status] ? "  • задан" : ""); color: "#526176"; wrapMode: Text.WordWrap }
            TextField {
                Layout.fillWidth: true
                text: fieldData.type === "secret" ? "" : String(window.settingsValues[fieldData.key] || "")
                placeholderText: fieldData.type === "secret" ? "Оставьте пустым, чтобы сохранить текущий токен" : ""
                echoMode: fieldData.type === "secret" ? TextInput.Password : TextInput.Normal
                selectByMouse: true
                onTextEdited: window.settingsValues[fieldData.key] = text
            }
        }
    }

    Component {
        id: boolSettingEditor
        CheckBox {
            property var fieldData: ({})
            Layout.fillWidth: true
            text: fieldData.label
            checked: Boolean(window.settingsValues[fieldData.key])
            onToggled: window.settingsValues[fieldData.key] = checked
        }
    }

    Component {
        id: directorySettingEditor
        RowLayout {
            property var fieldData: ({})
            Layout.fillWidth: true
            Label { Layout.preferredWidth: 255; text: fieldData.label; color: "#526176"; wrapMode: Text.WordWrap }
            TextField {
                Layout.fillWidth: true
                text: String(window.settingsValues[fieldData.key] || "")
                selectByMouse: true
                onTextEdited: window.settingsValues[fieldData.key] = text
            }
            Button { text: "Обзор…"; onClicked: window.chooseDirectory(fieldData.key) }
        }
    }

    Dialog {
        id: settingsDialog
        title: "Настройки приложения"
        modal: true
        anchors.centerIn: parent
        width: Math.min(window.width - 48, 1280)
        height: Math.min(window.height - 70, 760)
        standardButtons: Dialog.Save | Dialog.Cancel
        onAccepted: backend.saveSettings(window.settingsValues)
        ColumnLayout {
            anchors.fill: parent
            spacing: 8
            Label { Layout.fillWidth: true; text: "Настройки сгруппированы по контурам. Токены хранятся в переменных текущего пользователя Windows и никогда не показываются; пустое поле оставляет существующее значение."; color: "#64748b"; wrapMode: Text.WordWrap }
            TabBar {
                id: settingsTabs
                Layout.fillWidth: true
                TabButton { text: "GitLab и правила" }
                TabButton { text: "Yandex Tracker" }
                TabButton { text: "Проверки и оповещения" }
                TabButton { text: "Раннер EDT" }
                TabButton { text: "Токены" }
            }
            StackLayout {
                Layout.fillWidth: true
                Layout.fillHeight: true
                currentIndex: settingsTabs.currentIndex
                Repeater {
                    model: window.settingsGroups
                    delegate: ScrollView {
                        required property var modelData
                        clip: true
                        ColumnLayout {
                            width: parent.width
                            spacing: 6
                            Repeater {
                                model: modelData
                                delegate: Loader {
                                    required property var modelData
                                    Layout.fillWidth: true
                                    property var field: modelData
                                    sourceComponent: modelData.type === "bool" ? boolSettingEditor
                                        : (modelData.type === "directory" ? directorySettingEditor : textSettingEditor)
                                    onLoaded: item.fieldData = field
                                }
                            }
                        }
                    }
                }
            }
            Label { Layout.fillWidth: true; text: "Проверка TLS-сертификата GitLab отключена согласно настройке организации. Изменение адресов и правил применяется после перезапуска мониторинга."; color: "#64748b"; font.pixelSize: 11; wrapMode: Text.WordWrap }
        }
    }

    FolderDialog {
        id: directoryPicker
        title: "Выберите каталог"
        onAccepted: {
            const values = Object.assign({}, window.settingsValues)
            values[window.directorySettingKey] = backend.localPathFromUrl(selectedFolder)
            window.settingsValues = values
        }
    }

    Dialog {
        id: environmentDialog
        title: "Проверка окружения"
        modal: true
        anchors.centerIn: parent
        width: Math.min(window.width - 80, 760)
        height: Math.min(window.height - 80, 720)
        standardButtons: Dialog.Close
        ColumnLayout {
            anchors.fill: parent
            spacing: 10
            Label {
                Layout.fillWidth: true
                text: environmentManager.summary
                font.bold: true
                color: environmentManager.hasIssues ? "#9e3038" : "#245b48"
                wrapMode: Text.WordWrap
            }
            ScrollView {
                Layout.fillWidth: true
                Layout.fillHeight: true
                clip: true
                ColumnLayout {
                    width: parent.width
                    spacing: 8
                    Label { Layout.fillWidth: true; text: environmentManager.details; wrapMode: Text.WordWrap; color: "#344258" }
                    Repeater {
                        model: environmentManager.missingSettings
                        delegate: RowLayout {
                            required property var modelData
                            Layout.fillWidth: true
                            Label { Layout.preferredWidth: 210; text: modelData.name; wrapMode: Text.WordWrap; color: "#526176" }
                            TextField {
                                id: settingValue
                                Layout.fillWidth: true
                                placeholderText: modelData.hint
                                text: modelData.value
                                selectByMouse: true
                            }
                            Button { text: "Сохранить"; onClicked: environmentManager.saveSetting(modelData.name, settingValue.text) }
                        }
                    }
                    Repeater {
                        model: environmentManager.missingSecrets
                        delegate: RowLayout {
                            required property string modelData
                            Layout.fillWidth: true
                            Label { Layout.preferredWidth: 210; text: modelData; color: "#526176" }
                            TextField {
                                id: secretValue
                                Layout.fillWidth: true
                                placeholderText: "Вставьте токен; значение сохранится в HKCU"
                                echoMode: TextInput.Password
                                selectByMouse: true
                            }
                            Button { text: "Сохранить"; onClicked: { environmentManager.saveSecret(modelData, secretValue.text); secretValue.clear() } }
                        }
                    }
                }
            }
            Label { Layout.fillWidth: true; text: "Секреты хранятся в пользовательских переменных Windows. Python, Qt, Git, PowerShell, Java и BSL LS устанавливаются в локальный каталог приложения с проверкой контрольных сумм."; wrapMode: Text.WordWrap; color: "#738096"; font.pixelSize: 11 }
            RowLayout {
                Layout.fillWidth: true
                Button { text: "Проверить ещё раз"; enabled: !environmentManager.checking && !environmentManager.repairRunning; onClicked: environmentManager.checkNow() }
                Button { text: environmentManager.repairRunning ? "Установка…" : "Установить / исправить"; enabled: environmentManager.repairAvailable && !environmentManager.checking && !environmentManager.repairRunning; highlighted: true; onClicked: environmentManager.repair() }
                Button { text: "Открыть config.toml"; onClicked: backend.openConfig() }
                Item { Layout.fillWidth: true }
            }
        }
    }

    Dialog {
        id: reviewConfirm
        title: "Подтвердите запуск ревью"
        modal: true
        anchors.centerIn: parent
        standardButtons: Dialog.Yes | Dialog.No
        Label {
            width: 470
            wrapMode: Text.WordWrap
            text: "Для EDT-проверки раннер временно переключит рабочую копию на базу и ветку MR, запустит валидацию и вернёт исходную ветку. Убедитесь, что EDT свободен от отладки, а в рабочей копии нет незакоммиченных изменений.\n\n" + window.selectedTitle
        }
        onAccepted: backend.runReview(window.selectedUrl, window.selectedTitle)
    }

    Dialog {
        id: runnerDetails
        title: backend.runnerStatus
        modal: true
        anchors.centerIn: parent
        width: Math.min(window.width - 80, 900)
        height: Math.min(window.height - 80, 700)
        standardButtons: Dialog.Close
        ColumnLayout {
            anchors.fill: parent
            spacing: 10
            Label { Layout.fillWidth: true; text: backend.runnerError.length ? backend.runnerError : backend.runnerStatus; wrapMode: Text.WordWrap; color: backend.runnerError.length ? "#9e3038" : "#344258" }
            Label { text: "Вывод раннера"; font.bold: true; color: "#526176" }
            ScrollView {
                Layout.fillWidth: true
                Layout.fillHeight: true
                TextArea { text: backend.runnerLog; readOnly: true; wrapMode: TextEdit.NoWrap; font.family: "Consolas"; selectByMouse: true }
            }
        }
    }

    Connections {
        target: backend
        function onRunnerChanged() { if (backend.runnerError.length) runnerDetails.open() }
    }

    Connections {
        target: environmentManager
        function onChecked() { if (environmentManager.hasIssues) environmentDialog.open() }
    }
}

import QtQuick
import QtQuick.Controls
import QtQuick.Controls.Basic as Basic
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
    property var tableRestorePending: ({axioma: false, afl: false})
    property var tableRestoreSerial: ({axioma: 0, afl: 0})
    property string contextAxiomaIid: ""
    property string contextAxiomaUrl: ""
    property string contextAxiomaTitle: ""
    property string contextAflUrl: ""
    property string contextAflSonarUrl: ""
    property string contextAflPipelineUrl: ""
    property string directorySettingKey: ""
    property string fileSettingKey: ""
    property var settingsValues: ({})
    function chooseDirectory(key) {
        directorySettingKey = key
        directoryPicker.currentFolder = backend.directoryUrl(String(settingsValues[key] || ""))
        directoryPicker.open()
    }
    function chooseFile(key) {
        fileSettingKey = key
        filePicker.open()
    }
    property var settingsGroups: [
        [
            {key:"poll_interval",label:"Интервал опроса, сек"}, {key:"log_level",label:"Уровень журнала"}, {key:"database_path",label:"Файл базы состояния",type:"file"},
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
        if (tableRestorePending[side])
            return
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
        tableRestorePending[side] = true
    }

    function restoreTablePosition(side) {
        tableRestoreSerial[side] = Number(tableRestoreSerial[side] || 0) + 1
        const timer = side === "axioma" ? axiomaRestoreTimer : aflRestoreTimer
        timer.restart()
    }

    function applyTablePosition(side) {
        const snapshot = tableViewSnapshots[side]
        const serial = tableRestoreSerial[side]
        if (!snapshot) {
            tableRestorePending[side] = false
            return
        }
        Qt.callLater(function() {
            if (tableRestoreSerial[side] !== serial)
                return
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
            tableViewSnapshots[side] = null
            tableRestorePending[side] = false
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

    Timer {
        id: axiomaRestoreTimer
        interval: 180
        repeat: false
        onTriggered: window.applyTablePosition("axioma")
    }

    Timer {
        id: aflRestoreTimer
        interval: 180
        repeat: false
        onTriggered: window.applyTablePosition("afl")
    }

    Timer {
        id: searchDebounceTimer
        interval: 160
        repeat: false
        onTriggered: mrModel.setSearch(search.text)
    }

    Menu {
        id: axiomaContextMenu
        MenuItem { text: "Скопировать ссылку на MR"; onTriggered: backend.copyMrLink("axioma", window.contextAxiomaUrl) }
        MenuItem { text: "Открыть все задачи в Yandex Tracker"; onTriggered: backend.openTrackerTasks(window.contextAxiomaIid) }
        MenuItem {
            text: "Обновить задачу в Tracker"
            enabled: !backend.status7Progress
            onTriggered: trackerUpdateDialog.showFor(window.contextAxiomaIid, window.contextAxiomaUrl)
        }
        MenuItem { text: "Обновить метки MR (статус 7)"; enabled: !backend.status7Progress; onTriggered: backend.updateMrTrackerMetadata(window.contextAxiomaIid, window.contextAxiomaUrl) }
        MenuSeparator {}
        MenuItem {
            text: "Запустить ревью"
            enabled: !backend.runnerRunning
            onTriggered: {
                window.selectedUrl = window.contextAxiomaUrl
                window.selectedTitle = window.contextAxiomaTitle
                reviewConfirm.open()
            }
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
                checked: label === "Все метки"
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
        spacing: 8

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
                Basic.TextField {
                    id: search
                    objectName: "mrSearch"
                    color: "#172438"
                    placeholderTextColor: "#536177"
                    selectionColor: "#315faf"
                    selectedTextColor: "#ffffff"
                    Layout.fillWidth: true
                    placeholderText: "Поиск по заголовку MR, номеру задачи, автору или ветке…"
                    selectByMouse: true
                    onTextChanged: searchDebounceTimer.restart()
                    onAccepted: {
                        searchDebounceTimer.stop()
                        mrModel.setSearch(text)
                    }
                    background: Rectangle { radius: 7; color: "#f8fafc"; border.color: search.activeFocus ? "#5278b9" : "#d8e0ea" }
                }
                Label { text: "Состояние"; color: "#536177"; font.pixelSize: 12 }
                Button {
                    id: stateFilterButton
                    implicitWidth: 155
                    text: mrModel.stateFilterSummary
                    onClicked: stateFilterPopup.open()
                }
                Label { text: "Метка"; color: "#536177"; font.pixelSize: 12 }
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
                            readonly property bool reviewing: backend.runnerReviewRunning && backend.runnerIid === iid
                            width: mrList.width; height: 43
                            color: reviewing ? "#e4f0ff" : (index === mrList.currentIndex ? "#dce8f7" : rowColor)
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
                                Label {
                                    width: parent.width * (reviewing ? 0.13 : 0.10)
                                    text: gitlabState
                                    color: textColor
                                    elide: Text.ElideRight
                                    verticalAlignment: Text.AlignVCenter
                                    leftPadding: reviewing ? 18 : 0
                                }
                                Label { width: parent.width * 0.20; text: author; color: textColor; elide: Text.ElideRight; verticalAlignment: Text.AlignVCenter; ToolTip.text: author; ToolTip.visible: authorMouse.containsMouse; MouseArea { id: authorMouse; anchors.fill: parent; acceptedButtons: Qt.NoButton; hoverEnabled: true } }
                                Label {
                                    width: parent.width * (reviewing ? 0.30 : 0.33); text: (doubtfulLink ? "? " : (linked ? "↔ " : "")) + title; color: "#1769aa"; font.underline: titleMouse.containsMouse; elide: Text.ElideRight; verticalAlignment: Text.AlignVCenter
                                    ToolTip.text: title; ToolTip.visible: titleMouse.containsMouse
                                    MouseArea { id: titleMouse; anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor; onPressed: { mrList.forceActiveFocus(); mrList.currentIndex = index; backend.selectAxioma(index) } onClicked: backend.openUrl(url) }
                                }
                            }
                            Item {
                                width: 16; height: 16
                                x: parent.width * 0.37 + 12
                                anchors.verticalCenter: parent.verticalCenter
                                visible: reviewing
                                z: 5
                                RotationAnimator on rotation { from: 0; to: 360; duration: 850; loops: Animation.Infinite; running: parent.visible }
                                Rectangle { anchors.fill: parent; radius: width / 2; color: "transparent"; border.color: "#9bbbe0"; border.width: 2 }
                                Rectangle { width: 5; height: 5; radius: 2.5; anchors.horizontalCenter: parent.horizontalCenter; y: 1; color: "#1769aa" }
                            }
                        }
                        Label { anchors.centerIn: parent; visible: mrList.count === 0; text: "MR Аксиомы не загружены"; color: "#8792a2" }
                    }
                    RowLayout {
                        Layout.fillWidth: true
                        Label { Layout.fillWidth: true; text: backend.status7Progress || backend.detail; color: backend.status === "Есть ошибки" ? "#a23b43" : "#738096"; elide: Text.ElideRight; ToolTip.visible: detailMouse.containsMouse; ToolTip.text: text; MouseArea { id: detailMouse; anchors.fill: parent; hoverEnabled: true } }
                        Button {
                            text: "Обновить задачу в Tracker"
                            enabled: mrList.currentIndex >= 0 && !backend.status7Progress
                            onClicked: {
                                const item = backend.reviewTarget(mrList.currentIndex)
                                if (item.url)
                                    trackerUpdateDialog.showFor(item.iid, item.url)
                            }
                        }
                        Button { text: "Открыть MR"; enabled: mrList.currentIndex >= 0; onClicked: backend.openMr("axioma", mrList.currentIndex) }
                        Button {
                            text: backend.runnerReviewRunning ? (backend.runnerCancelRequested ? "Останавливаю…" : "Прервать ревью") : "Ревью выбранного"
                            enabled: backend.runnerReviewRunning ? !backend.runnerCancelRequested : (mrList.currentIndex >= 0 && !backend.runnerRunning)
                            highlighted: backend.runnerReviewRunning
                            onClicked: {
                                if (backend.runnerReviewRunning) {
                                    backend.cancelReview()
                                } else {
                                    const item = backend.reviewTarget(mrList.currentIndex)
                                    if (item.url) {
                                        window.selectedUrl = item.url
                                        window.selectedTitle = item.title
                                        reviewConfirm.open()
                                    }
                                }
                            }
                        }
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
                        Button { text: "Открыть MR АФЛ"; enabled: aflList.currentIndex >= 0; onClicked: backend.openMr("afl", aflList.currentIndex) }
                    }
                }
            }

        }
        RowLayout {
            Layout.fillWidth: true
            visible: backend.runnerRunning || backend.cachedReviewAvailable
                     || (backend.runnerStatus !== "Раннер не запускался"
                         && (!backend.runnerStatus.startsWith("Ревью завершилось") || backend.runnerResultMatchesSelection))
            spacing: 8
            Label {
                Layout.fillWidth: true
                text: backend.runnerRunning
                      ? (backend.runnerCancelRequested ? "Отменяю ревью; жду возврата исходной ветки…" : ((backend.runnerPublishing ? "Публикация: " : "Ревью: ") + backend.runnerStep))
                      : (backend.cachedReviewAvailable ? backend.cachedReviewStatus
                      : (backend.runnerStatus.startsWith("Ревью завершилось") && backend.runnerResultMatchesSelection
                         ? (backend.runnerError.length ? "Результат ревью · ошибка" : "Результат ревью")
                         : backend.runnerStatus))
                color: !backend.runnerRunning && backend.runnerError.length && (backend.runnerStatus.startsWith("Ревью завершилось") || backend.runnerStatus.startsWith("Ревью прервано:")) ? "#76243b" : "#1a5fb4"
                font.pixelSize: 14
                font.bold: backend.runnerRunning
                font.underline: !backend.runnerRunning && (backend.cachedReviewAvailable || (backend.runnerStatus.startsWith("Ревью завершилось") && backend.runnerResultMatchesSelection))
                elide: Text.ElideRight
                ToolTip.visible: runnerStatusHover.containsMouse
                ToolTip.text: backend.runnerRunning ? (backend.runnerCancelRequested ? "Раннер завершит текущий шаг, вернёт исходную ветку и удалит временные файлы" : backend.runnerStep) : (backend.cachedReviewAvailable ? "Открыть сохранённый результат ревью" : backend.runnerStatus)
                MouseArea {
                    id: runnerStatusHover
                    anchors.fill: parent
                    hoverEnabled: true
                    enabled: !backend.runnerRunning && (backend.cachedReviewAvailable || (backend.runnerStatus.startsWith("Ревью завершилось") && backend.runnerResultMatchesSelection))
                    cursorShape: enabled ? Qt.PointingHandCursor : Qt.ArrowCursor
                    onClicked: {
                        if (backend.cachedReviewAvailable) backend.openCachedReview()
                        runnerDetails.open()
                    }
                }
            }
            Label { text: backend.runnerElapsed; visible: backend.runnerReviewRunning; color: "#2863a5"; font.bold: true; font.pixelSize: 14; font.family: "Consolas" }
        }
        Label {
            id: updateStatus
            Layout.fillWidth: true
            text: updateManager.statusText
            color: updateManager.updateAvailable ? "#986b12" : "#8993a1"
            elide: Text.ElideRight
            font.pixelSize: 12
            ToolTip.visible: updateHover.containsMouse
            ToolTip.text: updateManager.statusText
            MouseArea { id: updateHover; anchors.fill: parent; hoverEnabled: true }
        }
        ColumnLayout {
            Layout.fillWidth: true
            spacing: 2

        RowLayout {
            Layout.fillWidth: true
            Label { text: "Связи и зависимости"; color: "#53657d"; font.pixelSize: 13 }
            Label {
                id: relationLabel
                Layout.fillWidth: true
                text: backend.relationText
                color: backend.relationUrl.length ? "#1769aa" : "#53657d"
                font.pixelSize: 13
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
            Layout.preferredHeight: 28
            spacing: 6
            Label { Layout.preferredWidth: 130; text: "Метки выбранного MR"; color: "#53657d"; font.pixelSize: 13; elide: Text.ElideRight }
            Flickable {
                id: selectedLabelsFlick
                Layout.fillWidth: true
                Layout.preferredHeight: 28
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
                            width: selectedChip.implicitWidth + 18
                            height: 26
                            radius: 4
                            color: modelData.background
                            anchors.verticalCenter: parent.verticalCenter
                            Label { id: selectedChip; anchors.centerIn: parent; text: modelData.name; color: modelData.foreground; font.pixelSize: 12; font.bold: true }
                        }
                    }
                }
            }
            Label {
                Layout.preferredWidth: 160
                text: backend.relatedLabelCaption
                color: "#53657d"
                font.pixelSize: 13
                elide: Text.ElideRight
                visible: backend.relatedLabelStyles.length > 0
            }
            Flickable {
                id: relatedLabelsFlick
                Layout.fillWidth: true
                Layout.minimumWidth: 0
                Layout.preferredHeight: 28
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
                            width: linkedChip.implicitWidth + 18
                            height: 26
                            radius: 4
                            color: modelData.background
                            anchors.verticalCenter: parent.verticalCenter
                            Label { id: linkedChip; anchors.centerIn: parent; text: modelData.name; color: modelData.foreground; font.pixelSize: 12; font.bold: true }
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
                Layout.minimumWidth: 520
                Layout.preferredWidth: 760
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
                Layout.minimumWidth: 420
                Layout.preferredWidth: 620
                text: String(window.settingsValues[fieldData.key] || "")
                selectByMouse: true
                onTextEdited: window.settingsValues[fieldData.key] = text
            }
            Button { text: "Обзор…"; onClicked: window.chooseDirectory(fieldData.key) }
        }
    }

    Component {
        id: fileSettingEditor
        RowLayout {
            property var fieldData: ({})
            Layout.fillWidth: true
            Label { Layout.preferredWidth: 255; text: fieldData.label; color: "#526176"; wrapMode: Text.WordWrap }
            TextField {
                Layout.fillWidth: true
                Layout.minimumWidth: 420
                Layout.preferredWidth: 620
                text: String(window.settingsValues[fieldData.key] || "")
                selectByMouse: true
                onTextEdited: window.settingsValues[fieldData.key] = text
            }
            Button { text: "Обзор…"; onClicked: window.chooseFile(fieldData.key) }
        }
    }

    Dialog {
        id: settingsDialog
        title: "Настройки приложения"
        modal: true
        anchors.centerIn: parent
        width: Math.min(window.width - 48, 1380)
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
                            width: Math.max(parent.width, 1100)
                            spacing: 6
                            Repeater {
                                model: modelData
                                delegate: Loader {
                                    required property var modelData
                                    Layout.fillWidth: true
                                    Layout.minimumWidth: 1060
                                    Layout.preferredWidth: 1200
                                    property var field: modelData
                                    sourceComponent: modelData.type === "bool" ? boolSettingEditor
                                        : (modelData.type === "directory" ? directorySettingEditor
                                        : (modelData.type === "file" ? fileSettingEditor : textSettingEditor))
                                    onLoaded: item.fieldData = field
                                }
                            }
                        }
                    }
                }
            }
            Label { Layout.fillWidth: true; text: "Изменение адресов и правил применяется после перезапуска мониторинга."; color: "#64748b"; font.pixelSize: 11; wrapMode: Text.WordWrap }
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

    FileDialog {
        id: filePicker
        title: "Выберите файл базы состояния"
        nameFilters: ["Базы SQLite (*.sqlite3 *.sqlite *.db)", "Все файлы (*)"]
        onAccepted: {
            const values = Object.assign({}, window.settingsValues)
            values[window.fileSettingKey] = backend.localPathFromUrl(selectedFile)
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
                    Label { text: "Yandex Tracker · необязательное подключение"; font.bold: true }
                    Label { Layout.fillWidth: true; text: environmentManager.trackerCheck; textFormat: Text.PlainText; wrapMode: Text.WordWrap }
                    Button {
                        text: "Настройки Yandex Tracker"
                        onClicked: {
                            environmentDialog.close()
                            window.settingsValues = backend.loadSettings()
                            settingsTabs.currentIndex = 1
                            settingsDialog.open()
                        }
                    }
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
                    ProgressBar {
                        Layout.fillWidth: true
                        visible: environmentManager.repairRunning
                        indeterminate: true
                    }
                    Label {
                        Layout.fillWidth: true
                        visible: environmentManager.repairRunning
                        text: environmentManager.repairStep
                        color: "#245b48"
                        font.bold: true
                        wrapMode: Text.Wrap
                    }
                    ScrollView {
                        Layout.fillWidth: true
                        Layout.preferredHeight: 190
                        visible: environmentManager.repairRunning || environmentManager.repairLog.length > 0
                        clip: true
                        TextArea {
                            id: repairLogView
                            text: environmentManager.repairLog
                            readOnly: true
                            selectByMouse: true
                            wrapMode: TextEdit.Wrap
                            font.family: "Consolas"
                            font.pixelSize: 11
                            background: Rectangle { color: "#f8fafc"; border.color: "#cbd3de"; radius: 3 }
                            onTextChanged: cursorPosition = length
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
        width: Math.min(window.width - 40, 640)
        height: Math.min(window.height - 40, 330)
        padding: 18
        ColumnLayout {
            anchors.fill: parent
            spacing: 14
            Label {
                Layout.fillWidth: true
                text: "Перед запуском проверьте рабочую копию"
                font.pixelSize: 18
                font.bold: true
                color: "#263951"
                wrapMode: Text.WordWrap
            }
            Rectangle {
                Layout.fillWidth: true
                Layout.fillHeight: true
                implicitHeight: 118
                radius: 7
                color: "#fff8e8"
                border.color: "#ead39c"
                ColumnLayout {
                    anchors.fill: parent
                    anchors.margins: 12
                    spacing: 7
                    Label {
                        Layout.fillWidth: true
                        text: "Для EDT-проверки раннер временно переключит рабочую копию на базу и ветку MR, выполнит проверку и вернёт исходную ветку."
                        font.pixelSize: 14
                        color: "#3f4651"
                        wrapMode: Text.WordWrap
                    }
                    Label {
                        Layout.fillWidth: true
                        text: "Перед продолжением убедитесь, что EDT не выполняет отладку и в рабочей копии нет незакоммиченных изменений."
                        font.pixelSize: 14
                        font.bold: true
                        color: "#744f13"
                        wrapMode: Text.WordWrap
                    }
                }
            }
            Label {
                Layout.fillWidth: true
                text: window.selectedTitle
                font.pixelSize: 14
                color: "#1769aa"
                wrapMode: Text.WordWrap
                maximumLineCount: 3
                elide: Text.ElideRight
            }
            RowLayout {
                Layout.fillWidth: true
                Item { Layout.fillWidth: true }
                Button {
                    text: "Отмена"
                    font.pixelSize: 14
                    implicitHeight: 40
                    onClicked: reviewConfirm.close()
                }
                Button {
                    text: "Запустить ревью"
                    font.pixelSize: 14
                    implicitHeight: 40
                    highlighted: true
                    onClicked: {
                        reviewConfirm.close()
                        backend.runReview(window.selectedUrl, window.selectedTitle)
                    }
                }
            }
        }
    }

    Dialog {
        id: runnerDetails
        title: backend.runnerPublishing ? "Публикация замечаний в MR" : (backend.runnerRunning ? "Ход ревью" : "Результат ревью")
        modal: true
        anchors.centerIn: parent
        width: Math.min(window.width - 80, 1080)
        height: Math.min(window.height - 60, 780)
        standardButtons: Dialog.Close
        ColumnLayout {
            anchors.fill: parent
            spacing: 10
            RowLayout {
                Layout.fillWidth: true
                Label { Layout.fillWidth: true; text: backend.runnerPublishing ? "Отправляю выбранные замечания…" : (backend.runnerError.length ? backend.runnerError : backend.runnerStatus); wrapMode: Text.WordWrap; color: backend.runnerError.length ? "#76243b" : "#344258"; font.bold: true }
                Label { text: "Время: " + backend.runnerElapsed; color: "#2863a5"; font.bold: true }
            }
            ProgressBar { Layout.fillWidth: true; visible: backend.runnerRunning; indeterminate: true }
            Label { Layout.fillWidth: true; visible: backend.runnerRunning; text: backend.runnerStep; wrapMode: Text.WordWrap; color: "#526176" }
            ColumnLayout {
                Layout.fillWidth: true
                visible: !backend.runnerReviewRunning
                spacing: 5
                Label { Layout.fillWidth: true; text: backend.runnerResultHeadline; color: backend.runnerResultColor; font.bold: true; wrapMode: Text.WordWrap }
                ScrollView {
                    Layout.fillWidth: true
                    Layout.preferredHeight: 150
                    visible: backend.runnerPublicationPreview.length > 0
                    clip: true
                    TextArea {
                        text: backend.runnerPublicationPreview
                        readOnly: true
                        selectByMouse: true
                        wrapMode: TextEdit.Wrap
                        color: backend.runnerResultColor
                        font.pixelSize: 12
                        background: Rectangle { color: "#fbfcfe"; border.color: "#e1e6ee"; radius: 3 }
                    }
                }
                RowLayout {
                    Layout.fillWidth: true
                    Button { text: "Опубликовать замечания в MR"; enabled: backend.runnerCanPublish; onClicked: publishNotesDialog.open() }
                    Label { Layout.fillWidth: true; text: backend.runnerPublishStatus; color: backend.runnerPublishError ? "#76243b" : "#64748b"; wrapMode: Text.WordWrap }
                }
            }
            Label { text: backend.runnerReviewRunning ? "Ход ревью" : "Техническая информация"; font.bold: true; color: "#526176" }
            ScrollView {
                Layout.fillWidth: true
                Layout.fillHeight: true
                TextArea {
                    id: runnerLogView
                    text: backend.runnerReportText.length > 0 ? backend.runnerReportText : backend.runnerLog
                    readOnly: true
                    wrapMode: TextEdit.Wrap
                    font.family: "Consolas"
                    selectByMouse: true
                    onTextChanged: cursorPosition = length
                }
            }
        }
    }

    Dialog {
        id: publishNotesDialog
        title: "Выбор замечаний для публикации"
        modal: true
        anchors.centerIn: parent
        width: Math.min(window.width * 0.94, 1680)
        height: Math.min(window.height * 0.92, 1050)
        ColumnLayout {
            anchors.fill: parent
            spacing: 8
            Label {
                Layout.fillWidth: true
                text: "Все замечания включены по умолчанию. Снимите отметки у тех, которые не нужно публиковать. Для inline-замечаний показан фрагмент diff."
                wrapMode: Text.WordWrap
                color: "#526176"
            }
            Label {
                Layout.fillWidth: true
                visible: backend.runnerBlockedNoteCount > 0
                text: "Не включено: " + backend.runnerBlockedNoteCount + " спорных замечаний, требующих сверки правил."
                wrapMode: Text.WordWrap
                color: "#76243b"
            }
            RowLayout {
                Layout.fillWidth: true
                Button { text: "Установить все"; onClicked: backend.selectAllRunnerNotes(true) }
                Button { text: "Снять все"; onClicked: backend.selectAllRunnerNotes(false) }
                Button { text: "Только inline"; onClicked: backend.selectOnlyRunnerInline() }
                Label { Layout.fillWidth: true; text: "Отмечено: " + backend.runnerSelectedNoteCount + " из " + backend.runnerTotalNoteCount + " · показано: " + backend.runnerNotes.length; horizontalAlignment: Text.AlignRight; color: "#64748b" }
            }
            RowLayout {
                Layout.fillWidth: true
                spacing: 8
                Label { text: "Критичность:"; color: "#526176"; font.bold: true }
                Repeater {
                    model: backend.runnerSeverityOptions
                    delegate: CheckBox {
                        required property var modelData
                        checked: modelData.checked
                        text: modelData.severity + " · " + modelData.count
                        onClicked: backend.toggleRunnerSeverity(modelData.severity)
                    }
                }
            }
            RowLayout {
                Layout.fillWidth: true
                spacing: 8
                Label { text: "Проверка:"; color: "#526176"; font.bold: true }
                Repeater {
                    model: backend.runnerAnalyzerOptions
                    delegate: CheckBox {
                        required property var modelData
                        checked: modelData.checked
                        text: modelData.analyzer + " · " + modelData.count
                        onClicked: backend.toggleRunnerAnalyzer(modelData.analyzer)
                    }
                }
            }
            ScrollView {
                Layout.fillWidth: true
                Layout.fillHeight: true
                clip: true
                ColumnLayout {
                    width: parent.width
                    Repeater {
                        model: backend.runnerNotes
                        delegate: Rectangle {
                            required property var modelData
                            required property int index
                            Layout.fillWidth: true
                            implicitHeight: noteCard.implicitHeight + 20
                            color: index % 2 === 0 ? "#f8fafc" : "#ffffff"
                            border.color: "#d8dee8"
                            radius: 4
                            ColumnLayout {
                                id: noteCard
                                anchors.fill: parent
                                anchors.margins: 8
                                spacing: 4
                                CheckBox {
                                    Layout.fillWidth: true
                                    checked: modelData.selected
                                    text: (index + 1) + ". " + (modelData.inDiff ? "В diff · inline" : "Вне diff · общее замечание") + " · [" + modelData.severity + "] " + modelData.rule
                                    onClicked: backend.setRunnerNoteSelected(modelData.noteIndex, checked)
                                }
                                Label { Layout.fillWidth: true; text: modelData.location; color: "#64748b"; wrapMode: Text.Wrap }
                                TextArea {
                                    id: inlineDiffText
                                    Layout.fillWidth: true
                                    Layout.preferredHeight: Math.min(190, Math.max(42, contentHeight + topPadding + bottomPadding + 8))
                                    visible: modelData.inDiff && modelData.diffExcerpt.length > 0
                                    text: modelData.diffHtml
                                    textFormat: TextEdit.RichText
                                    readOnly: true
                                    selectByMouse: true
                                    wrapMode: TextEdit.NoWrap
                                    font.family: "Consolas"
                                    font.pixelSize: 11
                                    color: "#c8d1df"
                                    background: Rectangle { color: "#171b22"; border.color: "#303946"; radius: 3 }
                                }
                                Label { Layout.fillWidth: true; text: modelData.body; color: "#28364a"; wrapMode: Text.Wrap }
                            }
                        }
                    }
                }
            }
            RowLayout {
                Layout.fillWidth: true
                Item { Layout.fillWidth: true }
                Button { text: "Отмена"; onClicked: publishNotesDialog.close() }
                Button {
                    text: "Опубликовать выбранные (" + backend.runnerSelectedNoteCount + ")"
                    enabled: backend.runnerSelectedNoteCount > 0 && !backend.runnerPublishing
                    highlighted: true
                    onClicked: { publishNotesDialog.close(); backend.publishRunnerNotes() }
                }
            }
        }
    }

    Dialog {
        id: trackerUpdateDialog
        modal: true
        anchors.centerIn: parent
        width: Math.min(window.width - 40, 560)
        title: "Обновить задачу в Tracker · MR " + iid
        property string iid: ""
        property string mrUrl: ""
        standardButtons: Dialog.Cancel
        function showFor(selectedIid, selectedUrl) {
            iid = selectedIid
            mrUrl = selectedUrl
            trackerBranch.clear()
            open()
        }
        ColumnLayout {
            anchors.fill: parent
            spacing: 10
            Label {
                Layout.fillWidth: true
                wrapMode: Text.WordWrap
                text: "Программа обновит АТП и статус задач. Для смерженного MR релиз определяется по Git-тегам в dev заказчика."
            }
            Label { text: "Ветка АФЛ" }
            TextField {
                id: trackerBranch
                Layout.fillWidth: true
                placeholderText: "Пусто — найти по связи MR или по номеру AFLT"
            }
            Button {
                Layout.alignment: Qt.AlignRight
                text: "Обновить задачи"
                highlighted: true
                enabled: !backend.status7Progress
                onClicked: {
                    trackerUpdateDialog.close()
                    backend.updateTrackerOnly(trackerUpdateDialog.iid, trackerUpdateDialog.mrUrl, trackerBranch.text)
                }
            }
        }
    }

    Dialog {
        id: actionResultDialog
        modal: true
        anchors.centerIn: parent
        width: Math.min(window.width - 40, 740)
        height: Math.min(window.height - 60, 430)
        standardButtons: Dialog.Ok
        contentItem: ScrollView {
            TextArea {
                id: actionResultText
                readOnly: true
                selectByMouse: true
                wrapMode: TextEdit.Wrap
                textFormat: TextEdit.PlainText
                font.pixelSize: 14
            }
        }
    }

    Connections {
        target: backend
        function onActionResult(title, detail) {
            actionResultDialog.title = title
            actionResultText.text = detail
            actionResultText.cursorPosition = 0
            actionResultDialog.open()
        }
    }

    Connections {
        target: environmentManager
        function onChecked() { if (environmentManager.hasIssues) environmentDialog.open() }
    }
}

package com.basstok.app

import androidx.compose.material3.adaptive.ExperimentalMaterial3AdaptiveApi
import androidx.compose.material3.adaptive.currentWindowAdaptiveInfoV2
import androidx.compose.material3.adaptive.layout.AnimatedPane
import androidx.compose.material3.adaptive.layout.ListDetailPaneScaffold
import androidx.compose.material3.adaptive.layout.ListDetailPaneScaffoldDefaults
import androidx.compose.material3.adaptive.layout.ListDetailPaneScaffoldRole
import androidx.compose.material3.adaptive.layout.PaneAdaptedValue
import androidx.compose.material3.adaptive.layout.PaneScaffoldDirective
import androidx.compose.material3.adaptive.layout.ThreePaneScaffoldDestinationItem
import androidx.compose.material3.adaptive.layout.calculatePaneScaffoldDirective
import androidx.compose.material3.adaptive.layout.calculateThreePaneScaffoldValue
import androidx.compose.runtime.Composable


// Engine-qualified selection and Back remain with the existing ViewModel.
// Material owns pane placement, visibility, transition and window/hinge adaptation;
// there is no second navigation history or device-size table. Only two panes exist.
@OptIn(ExperimentalMaterial3AdaptiveApi::class)
internal fun nativeListDetailValue(partitions: Int, detailSelected: Boolean) =
    calculateThreePaneScaffoldValue(
        maxHorizontalPartitions = minOf(2, partitions),
        adaptStrategies = ListDetailPaneScaffoldDefaults.adaptStrategies(),
        currentDestination = ThreePaneScaffoldDestinationItem<Unit>(
            if (detailSelected) ListDetailPaneScaffoldRole.Detail else ListDetailPaneScaffoldRole.List),
    )

@OptIn(ExperimentalMaterial3AdaptiveApi::class)
@Composable
internal fun NativeListDetail(
    detailSelected: Boolean,
    list: @Composable () -> Unit,
    detail: @Composable (showBack: Boolean) -> Unit,
) {
    val recommended = calculatePaneScaffoldDirective(currentWindowAdaptiveInfoV2())
    // The released adaptive API otherwise requests focus on the first input in
    // a pane. In an Inbox that opens the search keyboard without a user tap.
    // Keep every native layout/posture value; only opt out of automatic focus.
    val directive = PaneScaffoldDirective(
        maxHorizontalPartitions = recommended.maxHorizontalPartitions,
        horizontalPartitionSpacerSize = recommended.horizontalPartitionSpacerSize,
        maxVerticalPartitions = recommended.maxVerticalPartitions,
        verticalPartitionSpacerSize = recommended.verticalPartitionSpacerSize,
        defaultPanePreferredWidth = recommended.defaultPanePreferredWidth,
        defaultPanePreferredHeight = recommended.defaultPanePreferredHeight,
        excludedBounds = recommended.excludedBounds,
        shouldAutoFocusCurrentDestination = false,
    )
    val value = nativeListDetailValue(directive.maxHorizontalPartitions, detailSelected)
    ListDetailPaneScaffold(
        directive = directive,
        value = value,
        listPane = { AnimatedPane { list() } },
        detailPane = { AnimatedPane { detail(value[ListDetailPaneScaffoldRole.List] == PaneAdaptedValue.Hidden) } },
    )
}

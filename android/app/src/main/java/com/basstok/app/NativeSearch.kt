package com.basstok.app

import androidx.compose.foundation.layout.*
import androidx.compose.foundation.text.input.InputTransformation
import androidx.compose.foundation.text.input.TextFieldState
import androidx.compose.foundation.text.input.maxLength
import androidx.compose.material3.*
import androidx.compose.material3.adaptive.ExperimentalMaterial3AdaptiveApi
import androidx.compose.material3.adaptive.currentWindowAdaptiveInfoV2
import androidx.compose.material3.adaptive.layout.calculatePaneScaffoldDirective
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.testTag
import androidx.compose.ui.res.painterResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.window.core.layout.WindowSizeClass
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch

// Material owns search focus, expansion, predictive Back
// and popup/dialog geometry. The calling list continues to own its single query and results.
@OptIn(ExperimentalMaterial3Api::class, ExperimentalMaterial3AdaptiveApi::class)
@Composable
internal fun NativeSearch(
    field: TextFieldState,
    tag: String,
    onSubmit: ((String) -> Unit)? = null,
    navigateBack: (() -> Unit)? = null,
    search: SearchBarState = rememberSearchBarState(),
    scope: CoroutineScope = rememberCoroutineScope(),
    content: @Composable ColumnScope.(() -> Unit) -> Unit,
) {
    val keyboard = LocalSoftwareKeyboardController.current
    val expanded = search.currentValue == SearchBarValue.Expanded ||
        search.targetValue == SearchBarValue.Expanded
    val adaptive = currentWindowAdaptiveInfoV2()
    val docked = calculatePaneScaffoldDirective(adaptive).maxHorizontalPartitions > 1 ||
        adaptive.windowSizeClass.isWidthAtLeastBreakpoint(WindowSizeClass.WIDTH_DP_MEDIUM_LOWER_BOUND)
    val label = stringResource(R.string.comm_search)
    val dismiss: () -> Unit = {
        if (expanded || search.targetValue == SearchBarValue.Expanded)
            scope.launch { search.animateToCollapsed() }
        keyboard?.hide()
    }
    val submit: (String) -> Unit = { query ->
        if (query.isNotBlank()) onSubmit?.invoke(query)
        keyboard?.hide()
    }
    val input: @Composable (Boolean) -> Unit = { active ->
        SearchBarDefaults.InputField(
            textFieldState = field, searchBarState = search, onSearch = submit,
            modifier = Modifier.testTag(if (active) "$tag-expanded" else tag),
            placeholder = { Text(label) },
            leadingIcon = {
                if (active) IconButton(onClick = dismiss, modifier = Modifier.testTag("$tag-dismiss")) {
                    Icon(painterResource(R.drawable.ms_arrow_back), localized("Back"))
                } else Icon(painterResource(R.drawable.ms_search), null)
            },
            trailingIcon = if (field.text.isNotEmpty()) {{
                if (onSubmit != null) IconButton(onClick = { submit(field.text.toString()) }) {
                    Icon(painterResource(R.drawable.ms_arrow_forward), label)
                } else IconButton(onClick = { field.edit { replace(0, length, "") } }) {
                    Icon(painterResource(R.drawable.ms_close), localized("Clear"))
                }
            }} else null,
            inputTransformation = if (onSubmit == null) InputTransformation.maxLength(512) else null,
        )
    }
    Column(Modifier.fillMaxSize(), horizontalAlignment = Alignment.CenterHorizontally) {
        if (navigateBack != null) {
            AppBarWithSearch(state = search, inputField = { input(false) },
                navigationIcon = {
                    IconButton(onClick = navigateBack, modifier = Modifier.testTag("news-back")) {
                        Icon(painterResource(R.drawable.ms_arrow_back), localized("Back"))
                    }
                }, windowInsets = WindowInsets(0, 0, 0, 0))
        } else {
            SearchBar(state = search, inputField = { input(false) },
                // The stock docked popup measures its field at the native
                // input width. Do not stretch its wide anchor past that field.
                modifier = Modifier.then(if (docked) Modifier else Modifier.fillMaxWidth())
                    .padding(horizontal = 16.dp, vertical = 4.dp))
        }
        // Native expansion changes windows. Mount the caller's list in only one
        // place (the owner and its LazyListState are outside this presentation).
        if (!expanded) Column(Modifier.fillMaxWidth().weight(1f)) { content(dismiss) }
        if (docked) ExpandedDockedSearchBar(state = search, inputField = { input(true) },
            modifier = Modifier.testTag("$tag-docked")) { content(dismiss) }
        else ExpandedFullScreenSearchBar(state = search, inputField = { input(true) },
            modifier = Modifier.testTag("$tag-fullscreen")) { content(dismiss) }
    }
}

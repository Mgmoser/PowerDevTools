function Select-ObjectInteractive {
    <#
    .SYNOPSIS
        Interactive selection menu for piped objects with multi-select support.
    
    .DESCRIPTION
        Displays a terminal user interface (TUI) menu allowing users to select one or multiple
        objects from piped input using arrow keys, spacebar, and Enter. Supports search/filter,
        bulk selection, vim navigation, undo/redo, and more.
    
    .PARAMETER Property
        Property name to display for each object. If not specified, uses ToString().
    
    .PARAMETER SingleSelect
        If specified, allows only single selection.
    
    .PARAMETER Filter
        Initial filter string to apply to items.
    
    .PARAMETER AdditionalProperty
        Additional property to display in a second column.
    
    .PARAMETER ForegroundColor
        Foreground color for highlighted item. Default: Cyan.
    
    .PARAMETER BackgroundColor
        Background color for highlighted item. Default: DarkBlue.
    
    .EXAMPLE
        Get-Process | Select-Interactive
    
    .EXAMPLE
        Get-ChildItem | Select-Interactive -Property Name
    
    .EXAMPLE
        @('Option1', 'Option2', 'Option3') | Select-Interactive -SingleSelect
    
    .EXAMPLE
        Get-Service | Select-Interactive -Property DisplayName -Filter "win"
    #>
    [CmdletBinding()]
    param(
        [Parameter(ValueFromPipeline = $true)]
        [object[]]$InputObject,
        
        [Parameter()]
        [string]$Property,
        
        [Parameter()]
        [switch]$SingleSelect,
        
        [Parameter()]
        [string]$Filter,
        
        [Parameter()]
        [string]$AdditionalProperty,
        
        [Parameter()]
        [ConsoleColor]$ForegroundColor = [ConsoleColor]::Black,
        
        [Parameter()]
        [ConsoleColor]$BackgroundColor = [ConsoleColor]::Green
    )
    
    begin {
        $items = @()
    }
    
    process {
        foreach ($obj in $InputObject) {
            $items += $obj
        }
    }
    
    end {
        if ($items.Count -eq 0) {
            Write-Warning "No items to select."
            return
        }
        
        # Prepare display strings
        $displayItems = foreach ($item in $items) {
            if ($Property) {
                $item.$Property
            } else {
                $item.ToString()
            }
        }
        
        # State management
        $selected = New-Object bool[] $items.Count  # Boolean array tracks which items are selected (by original index)
        $currentIndex = 0  # Current highlighted item index (within filtered list)
        # Range operator (..) creates array: 0, 1, 2, ..., items.Count-1
        $filteredIndices = 0..($items.Count - 1)  # Start with all items visible (array of original indices)
        $searchQuery = if ($Filter) { $Filter } else { "" }
        $searchMode = $false
        $selectionHistory = @()  # Stack for undo/redo (array of hashtables)
        $redoHistory = @()
        $lastLetterKey = $null  # Track last letter pressed for navigation timing
        $lastLetterTime = [DateTime]::MinValue  # Timestamp of last letter press
        $showHelp = $false
        $commandMode = $false
        $commandBuffer = ""
        $waitingForGNumber = $false  # State flag: waiting for number after 'g' key
        $gNumberBuffer = ""
        $sortMode = 0  # 0=original, 1=ascending, 2=descending
        # originalIndices maps display order to original item indices (allows sorting without reordering items array)
        $originalIndices = 0..($items.Count - 1)
        
        # Function to save selection state for undo
        function Save-SelectionState {
            try {
                # Create a deep copy of the selected array to avoid reference issues
                $selectedCopy = New-Object bool[] $selected.Length
                for ($i = 0; $i -lt $selected.Length; $i++) {
                    $selectedCopy[$i] = $selected[$i]
                }
                
                # Create a new hashtable each time to avoid duplicate key errors
                $state = @{
                    Selected = $selectedCopy
                    Timestamp = Get-Date
                }
                # $script: scope modifier accesses variables from parent function scope
                $script:selectionHistory += $state
                if ($script:selectionHistory.Count -gt 50) {
                    # Array slicing: [-50..-1] gets last 50 items (negative indices count from end)
                    $script:selectionHistory = $script:selectionHistory[-50..-1]
                }
                $script:redoHistory = @()  # Clear redo on new action
            } catch {
                # Silently handle any errors to prevent TUI disruption
                # This can happen if items are complex objects or dictionaries
            }
        }
        
        # Function to filter items
        function Filter-Items {
            param([string]$query)
            
            if ([string]::IsNullOrWhiteSpace($query)) {
                # Clone() creates a shallow copy of the array (new array with same values)
                $script:filteredIndices = $originalIndices.Clone()
                return
            }
            
            $queryLower = $query.ToLower()
            $filtered = @()
            
            # Filter based on sorted originalIndices
            foreach ($origIdx in $originalIndices) {
                $displayLower = $displayItems[$origIdx].ToLower()
                if ($displayLower.Contains($queryLower)) {
                    $filtered += $origIdx
                }
            }
            
            $script:filteredIndices = $filtered
            
            # Adjust current index if it's out of bounds (e.g., filter removed current item)
            # [Math]::Max ensures we don't go below 0, and use last valid index if needed
            if ($script:currentIndex -ge $script:filteredIndices.Count) {
                $script:currentIndex = [Math]::Max(0, $script:filteredIndices.Count - 1)
            }
        }
        
        # Function to get selected count
        function Get-SelectedCount {
            $count = 0
            foreach ($idx in $filteredIndices) {
                if ($selected[$idx]) { $count++ }
            }
            return $count
        }
        
        # Function to show help overlay
        function Show-Help {
            $helpLines = @(
                "KEYBOARD SHORTCUTS:",
                "",
                "Navigation:",
                "  Arrow Keys / j/k  - Move up/down",
                "  h/l              - Jump to first/last",
                "  PageUp/PageDown   - Scroll by page",
                "  g + number        - Jump to line",
                "  Letter key        - Jump to next item starting with letter",
                "  0                 - Jump to first",
                "  $                 - Jump to last",
                "",
                "Selection:",
                "  Space             - Toggle selection (auto-advance)",
                "  a                 - Select all visible",
                "  d                 - Deselect all",
                "  i                 - Invert selection",
                "  gg                - Jump to top and select",
                "  G                 - Jump to bottom and select",
                "",
                "Search:",
                "  /                 - Enter search mode",
                "  Esc (in search)   - Cancel search",
                "",
                "Other:",
                "  ?                 - Toggle this help",
                "  u                 - Undo",
                "  Ctrl+R            - Redo",
                "  s                 - Cycle sort mode",
                "  :                 - Command mode",
                "  Enter             - Confirm selection",
                "  Esc               - Cancel"
            )
            
            # $host - Standard PowerShell automatic variable: provides access to the PowerShell host application
            $windowWidth = $host.UI.RawUI.WindowSize.Width
            $windowHeight = $host.UI.RawUI.WindowSize.Height
            $helpWidth = 50
            $helpHeight = $helpLines.Count + 2
            # Center the help overlay: calculate starting X/Y positions
            # [Math]::Max prevents negative values if window is too small
            $startX = [Math]::Max(0, ($windowWidth - $helpWidth) / 2)
            $startY = [Math]::Max(0, ($windowHeight - $helpHeight) / 2)
            
            # Draw background
            for ($y = 0; $y -lt $helpHeight; $y++) {
                $pos = $host.UI.RawUI.CursorPosition
                $pos.X = $startX
                $pos.Y = $startY + $y
                $host.UI.RawUI.CursorPosition = $pos
                # String multiplication: creates a string of spaces (PowerShell feature)
                Write-Host (" " * $helpWidth) -BackgroundColor DarkGray -NoNewline
            }
            
            # Draw text
            for ($i = 0; $i -lt $helpLines.Count; $i++) {
                $pos = $host.UI.RawUI.CursorPosition
                $pos.X = $startX + 1
                $pos.Y = $startY + $i + 1
                $host.UI.RawUI.CursorPosition = $pos
                Write-Host $helpLines[$i] -ForegroundColor White -BackgroundColor DarkGray
            }
        }
        
        # Function to show preview
        function Show-Preview {
            if ($filteredIndices.Count -eq 0) { return }
            
            $originalIdx = $filteredIndices[$currentIndex]
            $item = $items[$originalIdx]
            
            $previewLines = @()
            $previewLines += "Preview:"
            
            if ($item -is [PSCustomObject] -or $item.GetType().Name -eq "PSObject") {
                $props = $item.PSObject.Properties
                foreach ($prop in $props) {
                    $val = $prop.Value
                    if ($val -is [array]) {
                        $val = "Array[$($val.Length)]"
                    } elseif ($val -is [hashtable]) {
                        $val = "Hashtable"
                    } else {
                        $valStr = $val.ToString()
                        if ($valStr.Length -gt 50) {
                            $valStr = $valStr.Substring(0, 47) + "..."
                        }
                        $val = $valStr
                    }
                    $previewLines += "  $($prop.Name): $val"
                }
            } else {
                $previewLines += "  $($item.ToString())"
            }
            
            # $host - Standard PowerShell automatic variable: provides access to the PowerShell host application
            $windowWidth = $host.UI.RawUI.WindowSize.Width
            $previewStartY = $startPosition.Y + $filteredIndices.Count + 1
            
            for ($i = 0; $i -lt $previewLines.Count; $i++) {
                # $host - Standard PowerShell automatic variable: provides access to the PowerShell host application
                $pos = $host.UI.RawUI.CursorPosition
                $pos.X = 0
                $pos.Y = $previewStartY + $i
                $host.UI.RawUI.CursorPosition = $pos
                $line = $previewLines[$i]
                if ($line.Length -gt $windowWidth) {
                    $line = $line.Substring(0, $windowWidth - 3) + "..."
                }
                Write-Host ($line + (" " * ($windowWidth - $line.Length))) -NoNewline
            }
        }
        
        # Function to process command mode
        function Process-Command {
            param([string]$cmd)
            
            $cmd = $cmd.Trim().ToLower()
            # Split on whitespace, max 2 parts: command and optional argument
            $parts = $cmd -split '\s+', 2
            
            switch ($parts[0]) {
                "save" {
                    $path = if ($parts.Length -gt 1) { $parts[1] } else { "selection.txt" }
                    $selectedIndices = @()
                    for ($i = 0; $i -lt $selected.Count; $i++) {
                        if ($selected[$i]) { $selectedIndices += $i }
                    }
                    $selectedIndices | Out-File $path
                    Write-Host "Selection saved to $path" -ForegroundColor Green
                    Start-Sleep -Milliseconds 1000
                }
                "load" {
                    $path = if ($parts.Length -gt 1) { $parts[1] } else { "selection.txt" }
                    if (Test-Path $path) {
                        $loaded = Get-Content $path | ForEach-Object { [int]$_ }
                        $selected = New-Object bool[] $items.Count
                        foreach ($idx in $loaded) {
                            if ($idx -ge 0 -and $idx -lt $items.Count) {
                                $selected[$idx] = $true
                            }
                        }
                        Write-Host "Selection loaded from $path" -ForegroundColor Green
                        Start-Sleep -Milliseconds 1000
                    } else {
                        Write-Host "File not found: $path" -ForegroundColor Red
                        Start-Sleep -Milliseconds 1000
                    }
                }
                "export" {
                    $path = if ($parts.Length -gt 1) { $parts[1] } else { "selection.json" }
                    $selectedItems = @()
                    for ($i = 0; $i -lt $selected.Count; $i++) {
                        if ($selected[$i]) {
                            $selectedItems += $items[$i]
                        }
                    }
                    $selectedItems | ConvertTo-Json -Depth 10 | Out-File $path
                    Write-Host "Selection exported to $path" -ForegroundColor Green
                    Start-Sleep -Milliseconds 1000
                }
                default {
                    Write-Host "Unknown command. Available: save, load, export" -ForegroundColor Red
                    Start-Sleep -Milliseconds 1000
                }
            }
        }
        
        # Function to render menu
        function Show-Menu {
            param(
                [int]$highlightIndex, 
                [bool[]]$selectedState, 
                [int[]]$visibleIndices, 
                [string]$searchText = "",
                [ConsoleColor]$fgColor = $ForegroundColor,
                [ConsoleColor]$bgColor = $BackgroundColor
            )
            
            # Move cursor to start position
            $pos = $host.UI.RawUI.CursorPosition
            $pos.X = $startPosition.X
            $pos.Y = $startPosition.Y
            $host.UI.RawUI.CursorPosition = $pos
            
            # Build and render menu lines
            for ($i = 0; $i -lt $visibleIndices.Count; $i++) {
                $originalIdx = $visibleIndices[$i]
                $prefix = if ($selectedState[$originalIdx]) { "[X] " } else { "[ ] " }
                $displayText = $displayItems[$originalIdx]
                
                # Highlight search matches
                # [regex]::Escape() escapes special regex characters so search text is treated literally
                if ($searchText -and $displayText -match [regex]::Escape($searchText)) {
                    # Simple highlighting - could be enhanced
                }
                
                # Add additional property if specified
                if ($AdditionalProperty) {
                    try {
                        $addProp = $items[$originalIdx].$AdditionalProperty
                        $displayText += " | $addProp"
                    } catch {
                        # Property doesn't exist, skip
                    }
                }
                
                # Truncate if too long
                $maxWidth = [Math]::Min(70, $host.UI.RawUI.WindowSize.Width - 10)
                if ($displayText.Length -gt $maxWidth) {
                    $displayText = $displayText.Substring(0, $maxWidth - 3) + "..."
                }
                
                $line = "$prefix$displayText"
                $windowWidth = $host.UI.RawUI.WindowSize.Width
                
                # Clear the line first by writing spaces across full width
                # String multiplication creates repeated characters
                Write-Host (" " * $windowWidth) -NoNewline
                
                # Move cursor back to start of line
                $pos = $host.UI.RawUI.CursorPosition
                $pos.X = $startPosition.X
                $host.UI.RawUI.CursorPosition = $pos
                
                # Write the line with appropriate colors
                if ($i -eq $highlightIndex) {
                    Write-Host $line -ForegroundColor $fgColor -BackgroundColor $bgColor -NoNewline
                } else {
                    Write-Host $line -NoNewline
                }
                
                # Move to next line
                $pos = $host.UI.RawUI.CursorPosition
                $pos.Y++
                $pos.X = $startPosition.X
                $host.UI.RawUI.CursorPosition = $pos
            }
            
            # Clear remaining lines if menu got shorter (e.g., after filtering)
            # Calculate difference between expected lines and actual cursor position
            $remainingLines = $visibleIndices.Count - ($host.UI.RawUI.CursorPosition.Y - $startPosition.Y)
            if ($remainingLines -lt 0) {
                # [Math]::Abs() gets absolute value (convert negative to positive)
                for ($i = 0; $i -lt [Math]::Abs($remainingLines); $i++) {
                    $pos = $host.UI.RawUI.CursorPosition
                    $pos.X = $startPosition.X
                    $host.UI.RawUI.CursorPosition = $pos
                    Write-Host (" " * $windowWidth) -NoNewline
                    $pos.Y++
                    $host.UI.RawUI.CursorPosition = $pos
                }
            }
        }
        
        # Function to render header
        function Show-Header {
            $pos = $host.UI.RawUI.CursorPosition
            $pos.X = 0
            $pos.Y = $headerPosition.Y
            $host.UI.RawUI.CursorPosition = $pos
            
            $selectedCount = Get-SelectedCount
            $totalCount = $items.Count
            $filteredCount = $filteredIndices.Count
            
            $headerText = "Selected: $selectedCount / Total: $totalCount"
            if ($filteredCount -lt $totalCount) {
                $headerText += " (Filtered: $filteredCount)"
            }
            if ($searchQuery) {
                $headerText += " | Search: $searchQuery"
            }
            if ($sortMode -eq 1) {
                $headerText += " | Sort: A-Z"
            } elseif ($sortMode -eq 2) {
                $headerText += " | Sort: Z-A"
            }
            
            $windowWidth = $host.UI.RawUI.WindowSize.Width
            if ($headerText.Length -gt $windowWidth) {
                $headerText = $headerText.Substring(0, $windowWidth - 3) + "..."
            }
            
            # Pad header text with spaces to fill entire line width (clears any leftover text)
            Write-Host ($headerText + (" " * ($windowWidth - $headerText.Length))) -ForegroundColor Yellow -NoNewline
            
            # Show help text or command mode
            $pos.Y++
            $host.UI.RawUI.CursorPosition = $pos
            
            if ($commandMode) {
                $cmdText = "Command: $commandBuffer"
                Write-Host ($cmdText + (" " * ($windowWidth - $cmdText.Length))) -ForegroundColor Cyan -NoNewline
            } elseif ($searchMode) {
                $searchText = "Search: $searchQuery"
                Write-Host ($searchText + (" " * ($windowWidth - $searchText.Length))) -ForegroundColor Green -NoNewline
            } else {
                $helpText = "Use Arrow/Vim keys to navigate, Space to select, / to search, ? for help, Enter to confirm, Esc to cancel"
                if ($helpText.Length -gt $windowWidth) {
                    $helpText = $helpText.Substring(0, $windowWidth - 3) + "..."
                }
                Write-Host ($helpText + (" " * ($windowWidth - $helpText.Length))) -ForegroundColor Yellow -NoNewline
            }
        }
        
        # Apply initial filter
        if ($Filter) {
            Filter-Items -query $Filter
        }
        
        # Apply initial sort if needed
        function Apply-Sort {
            # Keep original items and displayItems intact
            # Only sort the originalIndices mapping
            if ($sortMode -eq 0) {
                $script:originalIndices = 0..($items.Count - 1)
            } elseif ($sortMode -eq 1) {
                # Sort ascending - create sorted index mapping
                # Sort-Object with script block { $displayItems[$_] } sorts indices by their display text
                # This creates a new array of indices in sorted order, without reordering the items array
                $script:originalIndices = 0..($items.Count - 1) | Sort-Object { $displayItems[$_] }
            } elseif ($sortMode -eq 2) {
                # Sort descending - create sorted index mapping
                $script:originalIndices = 0..($items.Count - 1) | Sort-Object { $displayItems[$_] } -Descending
            }
            # Reapply filter after sort
            Filter-Items -query $searchQuery
        }
        
        # Clear screen and save starting positions
        Clear-Host
        $headerPosition = $host.UI.RawUI.CursorPosition
        Show-Header
        Write-Host ""
        $startPosition = $host.UI.RawUI.CursorPosition
        
        # Initial render
        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
        
        # Main input loop
        $done = $false
        while (-not $done) {
            try {
                $key = $host.UI.RawUI.ReadKey("NoEcho,IncludeKeyDown")
            } catch {
                break
            }
            
            # Handle command mode
            if ($commandMode) {
                if ($key.VirtualKeyCode -eq 13) {  # Enter
                    Process-Command -cmd $commandBuffer
                    $commandMode = $false
                    $commandBuffer = ""
                    Clear-Host
                    $headerPosition = $host.UI.RawUI.CursorPosition
                    Show-Header
                    Write-Host ""
                    $startPosition = $host.UI.RawUI.CursorPosition
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                } elseif ($key.VirtualKeyCode -eq 27) {  # Esc
                    $commandMode = $false
                    $commandBuffer = ""
                    Clear-Host
                    $headerPosition = $host.UI.RawUI.CursorPosition
                    Show-Header
                    Write-Host ""
                    $startPosition = $host.UI.RawUI.CursorPosition
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                } elseif ($key.VirtualKeyCode -eq 8) {  # Backspace
                    if ($commandBuffer.Length -gt 0) {
                        $commandBuffer = $commandBuffer.Substring(0, $commandBuffer.Length - 1)
                        Show-Header
                    }
                } else {
                    $char = $key.Character
                    # Regex [ -~] matches printable ASCII characters (space through tilde)
                    if ($char -and $char -match '[ -~]') {  # Printable ASCII
                        $commandBuffer += $char
                        Show-Header
                    }
                }
                continue
            }
            
            # Handle search mode
            if ($searchMode) {
                if ($key.VirtualKeyCode -eq 13) {  # Enter
                    $searchMode = $false
                    Filter-Items -query $searchQuery
                    if ($currentIndex -ge $filteredIndices.Count) {
                        $currentIndex = [Math]::Max(0, $filteredIndices.Count - 1)
                    }
                    Clear-Host
                    $headerPosition = $host.UI.RawUI.CursorPosition
                    Show-Header
                    Write-Host ""
                    $startPosition = $host.UI.RawUI.CursorPosition
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                } elseif ($key.VirtualKeyCode -eq 27) {  # Esc
                    $searchMode = $false
                    $searchQuery = ""
                    Filter-Items -query ""
                    if ($currentIndex -ge $filteredIndices.Count) {
                        $currentIndex = [Math]::Max(0, $filteredIndices.Count - 1)
                    }
                    Clear-Host
                    $headerPosition = $host.UI.RawUI.CursorPosition
                    Show-Header
                    Write-Host ""
                    $startPosition = $host.UI.RawUI.CursorPosition
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                } elseif ($key.VirtualKeyCode -eq 8) {  # Backspace
                    if ($searchQuery.Length -gt 0) {
                        $searchQuery = $searchQuery.Substring(0, $searchQuery.Length - 1)
                        Filter-Items -query $searchQuery
                        if ($currentIndex -ge $filteredIndices.Count) {
                            $currentIndex = [Math]::Max(0, $filteredIndices.Count - 1)
                        }
                        Clear-Host
                        $headerPosition = $host.UI.RawUI.CursorPosition
                        Show-Header
                        Write-Host ""
                        $startPosition = $host.UI.RawUI.CursorPosition
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                    }
                } else {
                    $char = $key.Character
                    if ($char -and $char -match '[ -~]') {  # Printable ASCII
                        $searchQuery += $char
                        Filter-Items -query $searchQuery
                        if ($currentIndex -ge $filteredIndices.Count) {
                            $currentIndex = [Math]::Max(0, $filteredIndices.Count - 1)
                        }
                        Clear-Host
                        $headerPosition = $host.UI.RawUI.CursorPosition
                        Show-Header
                        Write-Host ""
                        $startPosition = $host.UI.RawUI.CursorPosition
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                    }
                }
                continue
            }
            
            # Handle waiting for g+number
            if ($waitingForGNumber) {
                if ($key.VirtualKeyCode -ge 48 -and $key.VirtualKeyCode -le 57) {  # 0-9
                    $gNumberBuffer += $key.Character
                    Show-Header
                } elseif ($key.VirtualKeyCode -eq 13) {  # Enter
                    # Regex '^\d+$' matches strings containing only digits (start to end)
                    if ($gNumberBuffer -match '^\d+$') {
                        # Convert to int and subtract 1 (user enters 1-based, we use 0-based)
                        $targetLine = [int]$gNumberBuffer - 1
                        if ($targetLine -ge 0 -and $targetLine -lt $filteredIndices.Count) {
                            $currentIndex = $targetLine
                            Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                        }
                    }
                    $waitingForGNumber = $false
                    $gNumberBuffer = ""
                } elseif ($key.VirtualKeyCode -eq 27) {  # Esc
                    $waitingForGNumber = $false
                    $gNumberBuffer = ""
                    Show-Header
                }
                continue
            }
            
            # Handle letter navigation (jump to next item starting with letter)
            # Skip special command keys by checking VirtualKeyCode first
            $specialKeyCodes = @(65, 68, 73, 83, 85, 71, 74, 75, 72, 76)  # A, D, I, S, U, G, J, K, H, L
            $char = $key.Character
            $now = Get-Date
            # -notin operator checks if value is NOT in the array
            if ($char -and $char -match '[a-zA-Z]' -and $key.VirtualKeyCode -notin $specialKeyCodes) {
                # Calculate time difference in milliseconds for double-press detection
                $timeSinceLastLetter = ($now - $lastLetterTime).TotalMilliseconds
                # If same letter pressed within 1 second, cycle to next match
                if ($lastLetterKey -eq $char -and $timeSinceLastLetter -lt 1000) {
                    # Same letter pressed quickly - cycle to next match
                    $found = $false
                    for ($i = $currentIndex + 1; $i -lt $filteredIndices.Count; $i++) {
                        $displayLower = $displayItems[$filteredIndices[$i]].ToLower()
                        if ($displayLower.StartsWith($char.ToString().ToLower())) {
                            $currentIndex = $i
                            $found = $true
                            break
                        }
                    }
                    if (-not $found) {
                        # Wrap around
                        for ($i = 0; $i -lt $currentIndex; $i++) {
                            $displayLower = $displayItems[$filteredIndices[$i]].ToLower()
                            if ($displayLower.StartsWith($char.ToString().ToLower())) {
                                $currentIndex = $i
                                break
                            }
                        }
                    }
                } else {
                    # New letter - jump to first match
                    $found = $false
                    for ($i = $currentIndex + 1; $i -lt $filteredIndices.Count; $i++) {
                        $displayLower = $displayItems[$filteredIndices[$i]].ToLower()
                        if ($displayLower.StartsWith($char.ToString().ToLower())) {
                            $currentIndex = $i
                            $found = $true
                            break
                        }
                    }
                    if (-not $found) {
                        # Wrap around from start
                        for ($i = 0; $i -lt $filteredIndices.Count; $i++) {
                            $displayLower = $displayItems[$filteredIndices[$i]].ToLower()
                            if ($displayLower.StartsWith($char.ToString().ToLower())) {
                                $currentIndex = $i
                                break
                            }
                        }
                    }
                }
                $lastLetterKey = $char
                $lastLetterTime = $now
                Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery
                continue
            }
            
            # Main key handling
            switch ($key.VirtualKeyCode) {
                38 { # Up Arrow
                    if ($currentIndex -gt 0) {
                        $currentIndex--
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                    }
                }
                40 { # Down Arrow
                    if ($currentIndex -lt ($filteredIndices.Count - 1)) {
                        $currentIndex++
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                    }
                }
                33 { # PageUp
                    # Calculate page size as half the list (minimum 1)
                    # [Math]::Floor() rounds down to nearest integer
                    $pageSize = [Math]::Max(1, [Math]::Floor($filteredIndices.Count / 2))
                    $currentIndex = [Math]::Max(0, $currentIndex - $pageSize)
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                }
                34 { # PageDown
                    $pageSize = [Math]::Max(1, [Math]::Floor($filteredIndices.Count / 2))
                    # [Math]::Min() ensures we don't exceed array bounds
                    $currentIndex = [Math]::Min($filteredIndices.Count - 1, $currentIndex + $pageSize)
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                }
                74 { # J key (down)
                    if ($currentIndex -lt ($filteredIndices.Count - 1)) {
                        $currentIndex++
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                    }
                }
                75 { # K key (up)
                    if ($currentIndex -gt 0) {
                        $currentIndex--
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                    }
                }
                72 { # H key (go to first)
                    if ($currentIndex -gt 0) {
                        $currentIndex = 0
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                    }
                }
                76 { # L key (go to last)
                    if ($currentIndex -lt ($filteredIndices.Count - 1)) {
                        $currentIndex = $filteredIndices.Count - 1
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                    }
                }
                48 { # 0 key (go to first)
                    if ($filteredIndices.Count -gt 0) {
                        $currentIndex = 0
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                    }
                }
                191 { # / key (forward slash - enter search)
                    $searchMode = $true
                    $searchQuery = ""
                    Show-Header
                }
                63 { # ? key (question mark - toggle help)
                    $showHelp = -not $showHelp
                    Clear-Host
                    $headerPosition = $host.UI.RawUI.CursorPosition
                    Show-Header
                    Write-Host ""
                    $startPosition = $host.UI.RawUI.CursorPosition
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                    if ($showHelp) {
                        Show-Help
                    }
                }
                85 { # U key (undo)
                    if ($selectionHistory.Count -gt 0) {
                        $redoState = @{
                            Selected = $selected.Clone()
                            Timestamp = Get-Date
                        }
                        $redoHistory += $redoState
                        $lastState = $selectionHistory[-1]
                        $selected = $lastState.Selected.Clone()
                        # Array slicing: [0..(Count-2)] removes last element (all but last)
                        $selectionHistory = $selectionHistory[0..($selectionHistory.Count - 2)]
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                    }
                }
                83 { # S key (sort)
                    # Modulo operator (%) cycles: 0->1->2->0 (original->ascending->descending->original)
                    $sortMode = ($sortMode + 1) % 3
                    Save-SelectionState
                    Apply-Sort
                    $currentIndex = 0
                    Clear-Host
                    $headerPosition = $host.UI.RawUI.CursorPosition
                    Show-Header
                    Write-Host ""
                    $startPosition = $host.UI.RawUI.CursorPosition
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                }
                71 { # G key (go to last or part of gg)
                    # Check if this is second 'g' in 'gg' by timing
                    $now = Get-Date
                    # If last key was 'g', calculate time difference; otherwise use large number (not a double-press)
                    $timeSinceLastG = if ($lastLetterKey -eq 'g') { ($now - $lastLetterTime).TotalMilliseconds } else { 10000 }
                    # If pressed within 500ms, treat as 'gg' (double-press)
                    if ($timeSinceLastG -lt 500) {
                        # This is 'gg' - jump to top and select
                        $currentIndex = 0
                        $originalIdx = $filteredIndices[$currentIndex]
                        Save-SelectionState
                        $selected[$originalIdx] = $true
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                    } else {
                        # Just 'G' - jump to last
                        if ($filteredIndices.Count -gt 0) {
                            $currentIndex = $filteredIndices.Count - 1
                            Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                        }
                    }
                    $lastLetterKey = 'g'
                    $lastLetterTime = $now
                }
                65 { # A key (select all visible)
                    Save-SelectionState
                    foreach ($idx in $filteredIndices) {
                        $selected[$idx] = $true
                    }
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                }
                68 { # D key (deselect all)
                    Save-SelectionState
                    foreach ($idx in $filteredIndices) {
                        $selected[$idx] = $false
                    }
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                }
                73 { # I key (invert selection)
                    Save-SelectionState
                    foreach ($idx in $filteredIndices) {
                        $selected[$idx] = -not $selected[$idx]
                    }
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                }
                58 { # : key (colon - command mode)
                    $commandMode = $true
                    $commandBuffer = ""
                    Show-Header
                }
                32 { # Space
                    if ($filteredIndices.Count -gt 0) {
                        $originalIdx = $filteredIndices[$currentIndex]
                        Save-SelectionState
                        # -not operator toggles boolean value (true->false, false->true)
                        $selected[$originalIdx] = -not $selected[$originalIdx]
                        if ($SingleSelect -and $selected[$originalIdx]) {
                            # Deselect all others
                            for ($i = 0; $i -lt $selected.Count; $i++) {
                                if ($i -ne $originalIdx) {
                                    $selected[$i] = $false
                                }
                            }
                        }
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                        
                        # Auto-advance to next item if not at the end
                        if ($currentIndex -lt ($filteredIndices.Count - 1)) {
                            $currentIndex++
                            Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                        }
                    }
                }
                13 { # Enter
                    $done = $true
                }
                27 { # Esc
                    Clear-Host
                    return
                }
                default {
                    # Check for Ctrl+R (redo) - VirtualKeyCode 82 with ControlKey
                    # Bitwise AND (-band) checks if Control key flag (bit 2) is set
                    if ($key.VirtualKeyCode -eq 82 -and $key.ControlKeyState -band 2) {
                        if ($redoHistory.Count -gt 0) {
                            $undoState = @{
                                Selected = $selected.Clone()
                                Timestamp = Get-Date
                            }
                            $selectionHistory += $undoState
                            $lastRedo = $redoHistory[-1]
                            $selected = $lastRedo.Selected.Clone()
                            # Remove last element from redo history (array slicing)
                            $redoHistory = $redoHistory[0..($redoHistory.Count - 2)]
                            Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                        }
                    }
                    # Check for Ctrl+C (copy) - VirtualKeyCode 67 with ControlKey
                    elseif ($key.VirtualKeyCode -eq 67 -and $key.ControlKeyState -band 2) {
                        $selectedItems = @()
                        for ($i = 0; $i -lt $selected.Count; $i++) {
                            if ($selected[$i]) {
                                $selectedItems += $displayItems[$i]
                            }
                        }
                        # -join operator combines array elements with separator
                        # `r`n is PowerShell escape sequence for carriage return + line feed (Windows line ending)
                        $clipboardText = $selectedItems -join "`r`n"
                        Set-Clipboard -Value $clipboardText
                        Write-Host "Copied $($selectedItems.Count) items to clipboard" -ForegroundColor Green
                        Start-Sleep -Milliseconds 500
                        Clear-Host
                        $headerPosition = $host.UI.RawUI.CursorPosition
                        Show-Header
                        Write-Host ""
                        $startPosition = $host.UI.RawUI.CursorPosition
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                    }
                    # Check for Ctrl+S (save) - VirtualKeyCode 83 with ControlKey
                    elseif ($key.VirtualKeyCode -eq 83 -and $key.ControlKeyState -band 2) {
                        $selectedIndices = @()
                        for ($i = 0; $i -lt $selected.Count; $i++) {
                            if ($selected[$i]) { $selectedIndices += $i }
                        }
                        $selectedIndices | Out-File "selection.txt"
                        Write-Host "Selection saved to selection.txt" -ForegroundColor Green
                        Start-Sleep -Milliseconds 500
                        Clear-Host
                        $headerPosition = $host.UI.RawUI.CursorPosition
                        Show-Header
                        Write-Host ""
                        $startPosition = $host.UI.RawUI.CursorPosition
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                    }
                    # Check for Ctrl+L (load) - VirtualKeyCode 76 with ControlKey
                    elseif ($key.VirtualKeyCode -eq 76 -and $key.ControlKeyState -band 2) {
                        if (Test-Path "selection.txt") {
                            # $_ is automatic variable representing current pipeline object
                        # [int]$_ casts each line to integer (index number)
                        $loaded = Get-Content "selection.txt" | ForEach-Object { [int]$_ }
                            Save-SelectionState
                            $selected = New-Object bool[] $items.Count
                            foreach ($idx in $loaded) {
                                if ($idx -ge 0 -and $idx -lt $items.Count) {
                                    $selected[$idx] = $true
                                }
                            }
                            Write-Host "Selection loaded from selection.txt" -ForegroundColor Green
                            Start-Sleep -Milliseconds 500
                            Clear-Host
                            $headerPosition = $host.UI.RawUI.CursorPosition
                            Show-Header
                            Write-Host ""
                            $startPosition = $host.UI.RawUI.CursorPosition
                            Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                        } else {
                            Write-Host "File not found: selection.txt" -ForegroundColor Red
                            Start-Sleep -Milliseconds 500
                            Clear-Host
                            $headerPosition = $host.UI.RawUI.CursorPosition
                            Show-Header
                            Write-Host ""
                            $startPosition = $host.UI.RawUI.CursorPosition
                            Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $ForegroundColor -bgColor $BackgroundColor
                        }
                    }
                    # Check for g key (wait for number)
                    # -not ($key.ControlKeyState -band 2) ensures Ctrl is NOT pressed
                    elseif ($key.VirtualKeyCode -eq 71 -and -not ($key.ControlKeyState -band 2)) {
                        $now = Get-Date
                        $timeSinceLastG = if ($lastLetterKey -eq 'g') { ($now - $lastLetterTime).TotalMilliseconds } else { 10000 }
                        # If not a double-press (>= 500ms), enter "g+number" mode
                        if ($timeSinceLastG -ge 500) {
                            # Not part of 'gg', so wait for number
                            $waitingForGNumber = $true
                            $gNumberBuffer = ""
                            Show-Header
                        }
                    }
                }
            }
            
            # Update header after actions
            Show-Header
        }
        
        # Return selected items
        Clear-Host
        $selectedIndices = @()
        for ($i = 0; $i -lt $selected.Count; $i++) {
            if ($selected[$i]) {
                $selectedIndices += $i
            }
        }
        
        if ($selectedIndices.Count -eq 0) {
            Write-Warning "No items selected."
            return
        }
        
        # Return items in original order (before any sorting)
        # Note: selectedIndices contains original item indices regardless of sort mode
        # because $selected array always uses original indices, and sorting only affects display order
        # So we can always return items[$idx] directly - no mapping needed
        foreach ($idx in $selectedIndices) {
            $items[$idx]
        }
    }
}

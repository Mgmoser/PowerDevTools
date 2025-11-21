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
        
        # ============================================================================
        # TERMINAL CAPABILITY DETECTION AND COMPATIBILITY LAYER
        # ============================================================================
        
        # Detect operating system (Windows vs Linux/macOS)
        $isWindowsOS = $false
        try {
            # PowerShell 3.0-4.0: Use environment variable
            if ($env:OS -eq "Windows_NT") {
                $isWindowsOS = $true
            } elseif (Get-Variable -Name "IsWindows" -ErrorAction SilentlyContinue) {
                # PowerShell 6.0+: Use automatic variable if available
                $isWindowsOS = $IsWindows
            } else {
                # Fallback: Check if running on Windows
                $isWindowsOS = ([System.Environment]::OSVersion.Platform -eq [System.PlatformID]::Win32NT)
            }
        } catch {
            # Default to Windows if detection fails (safer for older versions)
            $isWindowsOS = $true
        }
        
        # Detect PowerShell version
        $psVersion = 3.0
        try {
            if (Get-Variable -Name "PSVersionTable" -ErrorAction SilentlyContinue) {
                $psVersion = $PSVersionTable.PSVersion.Major + ($PSVersionTable.PSVersion.Minor / 10.0)
            }
        } catch {
            # Default to 3.0 if detection fails
        }
        
        # Test RawUI availability
        $hasRawUI = $false
        $rawUI = $null
        try {
            if ($host.UI -and $host.UI.RawUI) {
                # Try to access a property to ensure it's functional
                $null = $host.UI.RawUI.WindowSize
                $hasRawUI = $true
                $rawUI = $host.UI.RawUI
            }
        } catch {
            $hasRawUI = $false
        }
        
        # Test ANSI support
        $hasANSI = $false
        try {
            # PowerShell 7.0+ has better ANSI support
            if ($psVersion -ge 7.0) {
                # Check if terminal supports ANSI
                $hasANSI = $true  # PowerShell 7+ generally supports ANSI
            } elseif (-not $isWindowsOS) {
                # Linux/macOS terminals generally support ANSI
                $hasANSI = $true
            } else {
                # Windows: Check if ANSI is enabled (Windows 10 1607+)
                # Try to detect by checking if we can use ANSI escape sequences
                $hasANSI = $false  # Conservative default for older Windows
            }
        } catch {
            $hasANSI = $false
        }
        
        # Detect terminal background (light/dark)
        $terminalBackground = "unknown"
        $adaptiveFgColor = $ForegroundColor
        $adaptiveBgColor = $BackgroundColor
        try {
            if ($hasRawUI) {
                # Try to get background color from console
                $bgColor = $host.UI.RawUI.BackgroundColor
                # Map console colors to light/dark
                $darkColors = @([ConsoleColor]::Black, [ConsoleColor]::DarkBlue, [ConsoleColor]::DarkGreen, 
                               [ConsoleColor]::DarkCyan, [ConsoleColor]::DarkRed, [ConsoleColor]::DarkMagenta,
                               [ConsoleColor]::DarkYellow, [ConsoleColor]::DarkGray)
                $lightColors = @([ConsoleColor]::White, [ConsoleColor]::Yellow, [ConsoleColor]::Cyan,
                                [ConsoleColor]::Green, [ConsoleColor]::Magenta, [ConsoleColor]::Red,
                                [ConsoleColor]::Blue, [ConsoleColor]::Gray)
                
                if ($darkColors -contains $bgColor) {
                    $terminalBackground = "dark"
                } elseif ($lightColors -contains $bgColor) {
                    $terminalBackground = "light"
                }
            }
        } catch {
            # Detection failed, use defaults
        }
        
        # Set adaptive colors based on detected background
        if ($terminalBackground -eq "light") {
            # Light background: use dark text on light background
            if ($ForegroundColor -eq [ConsoleColor]::Black -and $BackgroundColor -eq [ConsoleColor]::Green) {
                # User is using defaults, adapt them
                $adaptiveFgColor = [ConsoleColor]::Black
                $adaptiveBgColor = [ConsoleColor]::Yellow
            }
        } elseif ($terminalBackground -eq "dark") {
            # Dark background: use light text on dark background
            if ($ForegroundColor -eq [ConsoleColor]::Black -and $BackgroundColor -eq [ConsoleColor]::Green) {
                # User is using defaults, adapt them
                $adaptiveFgColor = [ConsoleColor]::Cyan
                $adaptiveBgColor = [ConsoleColor]::DarkBlue
            }
        } else {
            # Unknown: use high-contrast defaults that work in both
            if ($ForegroundColor -eq [ConsoleColor]::Black -and $BackgroundColor -eq [ConsoleColor]::Green) {
                $adaptiveFgColor = [ConsoleColor]::White
                $adaptiveBgColor = [ConsoleColor]::DarkBlue
            }
        }
        
        # Override adaptive colors if user explicitly provided colors
        if ($PSBoundParameters.ContainsKey('ForegroundColor')) {
            $adaptiveFgColor = $ForegroundColor
        }
        if ($PSBoundParameters.ContainsKey('BackgroundColor')) {
            $adaptiveBgColor = $BackgroundColor
        }
        
        # ============================================================================
        # HELPER FUNCTIONS FOR TERMINAL OPERATIONS
        # ============================================================================
        
        # Get safe window size with fallbacks
        function Get-SafeWindowSize {
            try {
                if ($hasRawUI) {
                    $size = $rawUI.WindowSize
                    if ($size -and $size.Width -gt 0 -and $size.Height -gt 0) {
                        return @{ Width = $size.Width; Height = $size.Height }
                    }
                }
            } catch { }
            
            try {
                if ($hasRawUI) {
                    # Fallback to buffer size
                    $buffer = $rawUI.BufferSize
                    if ($buffer -and $buffer.Width -gt 0 -and $buffer.Height -gt 0) {
                        return @{ Width = $buffer.Width; Height = $buffer.Height }
                    }
                }
            } catch { }
            
            # Final fallback: default size
            return @{ Width = 80; Height = 24 }
        }
        
        # Get safe cursor position with fallbacks
        function Get-SafeCursorPosition {
            try {
                if ($hasRawUI) {
                    $pos = $rawUI.CursorPosition
                    if ($pos) {
                        return @{ X = $pos.X; Y = $pos.Y }
                    }
                }
            } catch { }
            
            # Fallback: return 0,0 if we can't get position
            return @{ X = 0; Y = 0 }
        }
        
        # Set cursor position with fallbacks
        function Set-SafeCursorPosition {
            param([int]$X, [int]$Y)
            
            try {
                if ($hasRawUI) {
                    $pos = $rawUI.CursorPosition
                    $pos.X = $X
                    $pos.Y = $Y
                    $rawUI.CursorPosition = $pos
                    return $true
                }
            } catch { }
            
            # Fallback: Use ANSI escape sequences
            if ($hasANSI) {
                try {
                    # ANSI: \e[<row>;<col>H (1-based, so add 1)
                    $ansiCode = "`e[$($Y + 1);$($X + 1)H"
                    [Console]::Write($ansiCode)
                    return $true
                } catch { }
            }
            
            # Degraded mode: can't position cursor
            return $false
        }
        
        # Write colored output with fallbacks
        function Write-ColoredOutput {
            param(
                [string]$Text,
                [ConsoleColor]$ForegroundColor = [ConsoleColor]::White,
                [ConsoleColor]$BackgroundColor = [ConsoleColor]::Black,
                [switch]$NoNewline
            )
            
            try {
                # Primary: Use Write-Host with colors
                if ($hasRawUI -or $isWindowsOS) {
                    Write-Host $Text -ForegroundColor $ForegroundColor -BackgroundColor $BackgroundColor -NoNewline:$NoNewline.IsPresent
                    return
                }
            } catch { }
            
            # Fallback: Use ANSI escape sequences
            if ($hasANSI) {
                try {
                    # ANSI color codes
                    $fgCodes = @{
                        [ConsoleColor]::Black = 30; [ConsoleColor]::DarkBlue = 34; [ConsoleColor]::DarkGreen = 32
                        [ConsoleColor]::DarkCyan = 36; [ConsoleColor]::DarkRed = 31; [ConsoleColor]::DarkMagenta = 35
                        [ConsoleColor]::DarkYellow = 33; [ConsoleColor]::DarkGray = 90; [ConsoleColor]::Gray = 37
                        [ConsoleColor]::Blue = 94; [ConsoleColor]::Green = 92; [ConsoleColor]::Cyan = 96
                        [ConsoleColor]::Red = 91; [ConsoleColor]::Magenta = 95; [ConsoleColor]::Yellow = 93
                        [ConsoleColor]::White = 97
                    }
                    $bgCodes = @{
                        [ConsoleColor]::Black = 40; [ConsoleColor]::DarkBlue = 44; [ConsoleColor]::DarkGreen = 42
                        [ConsoleColor]::DarkCyan = 46; [ConsoleColor]::DarkRed = 41; [ConsoleColor]::DarkMagenta = 45
                        [ConsoleColor]::DarkYellow = 43; [ConsoleColor]::DarkGray = 100; [ConsoleColor]::Gray = 47
                        [ConsoleColor]::Blue = 104; [ConsoleColor]::Green = 102; [ConsoleColor]::Cyan = 106
                        [ConsoleColor]::Red = 101; [ConsoleColor]::Magenta = 105; [ConsoleColor]::Yellow = 103
                        [ConsoleColor]::White = 107
                    }
                    
                    $fgCode = if ($fgCodes.ContainsKey($ForegroundColor)) { $fgCodes[$ForegroundColor] } else { 37 }
                    $bgCode = if ($bgCodes.ContainsKey($BackgroundColor)) { $bgCodes[$BackgroundColor] } else { 40 }
                    
                    $ansiCode = "`e[${fgCode};${bgCode}m$Text`e[0m"
                    if ($NoNewline) {
                        [Console]::Write($ansiCode)
                    } else {
                        [Console]::WriteLine($ansiCode)
                    }
                    return
                } catch { }
            }
            
            # Degraded: Use visual indicators
            $indicator = if ($BackgroundColor -ne [ConsoleColor]::Black) { ">>> " } else { "" }
            if ($NoNewline) {
                [Console]::Write("$indicator$Text")
            } else {
                [Console]::WriteLine("$indicator$Text")
            }
        }
        
        # Clear screen with fallbacks
        function Clear-ScreenSafe {
            try {
                if ($hasRawUI -or $isWindowsOS) {
                    Clear-Host
                    return $true
                }
            } catch { }
            
            # Fallback: Use ANSI clear screen
            if ($hasANSI) {
                try {
                    # ANSI: \e[2J clears screen, \e[H moves to top-left
                    [Console]::Write("`e[2J`e[H")
                    return $true
                } catch { }
            }
            
            # Degraded: Output multiple newlines
            try {
                [Console]::WriteLine("`n`n`n`n`n`n`n`n`n`n`n`n`n`n`n`n`n`n`n`n`n`n`n`n`n`n")
                return $true
            } catch {
                return $false
            }
        }
        
        # ============================================================================
        # END OF COMPATIBILITY LAYER
        # ============================================================================
        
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
            
            $windowSize = Get-SafeWindowSize
            $windowWidth = $windowSize.Width
            $windowHeight = $windowSize.Height
            $helpWidth = 50
            $helpHeight = $helpLines.Count + 2
            # Center the help overlay: calculate starting X/Y positions
            # [Math]::Max prevents negative values if window is too small
            $startX = [Math]::Max(0, [Math]::Floor(($windowWidth - $helpWidth) / 2))
            $startY = [Math]::Max(0, [Math]::Floor(($windowHeight - $helpHeight) / 2))
            
            # Draw background
            for ($y = 0; $y -lt $helpHeight; $y++) {
                Set-SafeCursorPosition -X $startX -Y ($startY + $y) | Out-Null
                # String multiplication: creates a string of spaces (PowerShell feature)
                Write-ColoredOutput -Text (" " * $helpWidth) -BackgroundColor DarkGray -NoNewline
            }
            
            # Draw text
            for ($i = 0; $i -lt $helpLines.Count; $i++) {
                Set-SafeCursorPosition -X ($startX + 1) -Y ($startY + $i + 1) | Out-Null
                Write-ColoredOutput -Text $helpLines[$i] -ForegroundColor White -BackgroundColor DarkGray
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
            
            $windowSize = Get-SafeWindowSize
            $windowWidth = $windowSize.Width
            $previewStartY = $script:startPositionY + $filteredIndices.Count + 1
            
            for ($i = 0; $i -lt $previewLines.Count; $i++) {
                Set-SafeCursorPosition -X 0 -Y ($previewStartY + $i) | Out-Null
                $line = $previewLines[$i]
                if ($line.Length -gt $windowWidth) {
                    $line = $line.Substring(0, $windowWidth - 3) + "..."
                }
                try {
                    Write-Host ($line + (" " * ($windowWidth - $line.Length))) -NoNewline
                } catch {
                    [Console]::Write(($line + (" " * ($windowWidth - $line.Length))))
                }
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
                    Write-ColoredOutput -Text "Selection saved to $path" -ForegroundColor Green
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
                        Write-ColoredOutput -Text "Selection loaded from $path" -ForegroundColor Green
                        Start-Sleep -Milliseconds 1000
                    } else {
                        Write-ColoredOutput -Text "File not found: $path" -ForegroundColor Red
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
                    Write-ColoredOutput -Text "Selection exported to $path" -ForegroundColor Green
                    Start-Sleep -Milliseconds 1000
                }
                default {
                    Write-ColoredOutput -Text "Unknown command. Available: save, load, export" -ForegroundColor Red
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
                [ConsoleColor]$fgColor = $adaptiveFgColor,
                [ConsoleColor]$bgColor = $adaptiveBgColor
            )
            
            # Move cursor to start position
            Set-SafeCursorPosition -X $script:startPositionX -Y $script:startPositionY | Out-Null
            
            $windowSize = Get-SafeWindowSize
            $windowWidth = $windowSize.Width
            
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
                $maxWidth = [Math]::Min(70, $windowWidth - 10)
                if ($displayText.Length -gt $maxWidth) {
                    $displayText = $displayText.Substring(0, $maxWidth - 3) + "..."
                }
                
                $line = "$prefix$displayText"
                
                # Clear the line first by writing spaces across full width
                # String multiplication creates repeated characters
                try {
                    Write-Host (" " * $windowWidth) -NoNewline
                } catch {
                    [Console]::Write((" " * $windowWidth))
                }
                
                # Move cursor back to start of line
                Set-SafeCursorPosition -X $script:startPositionX -Y ($script:startPositionY + $i) | Out-Null
                
                # Write the line with appropriate colors
                if ($i -eq $highlightIndex) {
                    Write-ColoredOutput -Text $line -ForegroundColor $fgColor -BackgroundColor $bgColor -NoNewline
                } else {
                    try {
                        Write-Host $line -NoNewline
                    } catch {
                        [Console]::Write($line)
                    }
                }
            }
            
            # Clear remaining lines if menu got shorter (e.g., after filtering)
            # Calculate difference between expected lines and actual cursor position
            $currentPos = Get-SafeCursorPosition
            $remainingLines = $visibleIndices.Count - ($currentPos.Y - $script:startPositionY)
            if ($remainingLines -lt 0) {
                # [Math]::Abs() gets absolute value (convert negative to positive)
                for ($i = 0; $i -lt [Math]::Abs($remainingLines); $i++) {
                    Set-SafeCursorPosition -X $script:startPositionX -Y ($script:startPositionY + $visibleIndices.Count + $i) | Out-Null
                    try {
                        Write-Host (" " * $windowWidth) -NoNewline
                    } catch {
                        [Console]::Write((" " * $windowWidth))
                    }
                }
            }
        }
        
        # Function to render header
        function Show-Header {
            Set-SafeCursorPosition -X 0 -Y $script:headerPositionY | Out-Null
            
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
            
            $windowSize = Get-SafeWindowSize
            $windowWidth = $windowSize.Width
            if ($headerText.Length -gt $windowWidth) {
                $headerText = $headerText.Substring(0, $windowWidth - 3) + "..."
            }
            
            # Pad header text with spaces to fill entire line width (clears any leftover text)
            Write-ColoredOutput -Text ($headerText + (" " * ($windowWidth - $headerText.Length))) -ForegroundColor Yellow -NoNewline
            
            # Show help text or command mode
            Set-SafeCursorPosition -X 0 -Y ($script:headerPositionY + 1) | Out-Null
            
            if ($commandMode) {
                $cmdText = "Command: $commandBuffer"
                Write-ColoredOutput -Text ($cmdText + (" " * ($windowWidth - $cmdText.Length))) -ForegroundColor Cyan -NoNewline
            } elseif ($searchMode) {
                $searchText = "Search: $searchQuery"
                Write-ColoredOutput -Text ($searchText + (" " * ($windowWidth - $searchText.Length))) -ForegroundColor Green -NoNewline
            } else {
                $helpText = "Use Arrow/Vim keys to navigate, Space to select, / to search, ? for help, Enter to confirm, Esc to cancel"
                if ($helpText.Length -gt $windowWidth) {
                    $helpText = $helpText.Substring(0, $windowWidth - 3) + "..."
                }
                Write-ColoredOutput -Text ($helpText + (" " * ($windowWidth - $helpText.Length))) -ForegroundColor Yellow -NoNewline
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
        Clear-ScreenSafe | Out-Null
        $headerPos = Get-SafeCursorPosition
        $script:headerPositionX = $headerPos.X
        $script:headerPositionY = $headerPos.Y
        Show-Header
        Write-Host ""
        $startPos = Get-SafeCursorPosition
        $script:startPositionX = $startPos.X
        $script:startPositionY = $startPos.Y
        
        # Initial render
        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
        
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
                    Clear-ScreenSafe | Out-Null
                    $headerPos = Get-SafeCursorPosition
                    $headerPositionX = $headerPos.X
                    $headerPositionY = $headerPos.Y
                    Show-Header
                    Write-Host ""
                    $startPos = Get-SafeCursorPosition
                    $startPositionX = $startPos.X
                    $startPositionY = $startPos.Y
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                } elseif ($key.VirtualKeyCode -eq 27) {  # Esc
                    $commandMode = $false
                    $commandBuffer = ""
                    Clear-ScreenSafe | Out-Null
                    $headerPos = Get-SafeCursorPosition
                    $headerPositionX = $headerPos.X
                    $headerPositionY = $headerPos.Y
                    Show-Header
                    Write-Host ""
                    $startPos = Get-SafeCursorPosition
                    $startPositionX = $startPos.X
                    $startPositionY = $startPos.Y
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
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
                    Clear-ScreenSafe | Out-Null
                    $headerPos = Get-SafeCursorPosition
                    $headerPositionX = $headerPos.X
                    $headerPositionY = $headerPos.Y
                    Show-Header
                    Write-Host ""
                    $startPos = Get-SafeCursorPosition
                    $startPositionX = $startPos.X
                    $startPositionY = $startPos.Y
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                } elseif ($key.VirtualKeyCode -eq 27) {  # Esc
                    $searchMode = $false
                    $searchQuery = ""
                    Filter-Items -query ""
                    if ($currentIndex -ge $filteredIndices.Count) {
                        $currentIndex = [Math]::Max(0, $filteredIndices.Count - 1)
                    }
                    Clear-ScreenSafe | Out-Null
                    $headerPos = Get-SafeCursorPosition
                    $headerPositionX = $headerPos.X
                    $headerPositionY = $headerPos.Y
                    Show-Header
                    Write-Host ""
                    $startPos = Get-SafeCursorPosition
                    $startPositionX = $startPos.X
                    $startPositionY = $startPos.Y
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                } elseif ($key.VirtualKeyCode -eq 8) {  # Backspace
                    if ($searchQuery.Length -gt 0) {
                        $searchQuery = $searchQuery.Substring(0, $searchQuery.Length - 1)
                        Filter-Items -query $searchQuery
                        if ($currentIndex -ge $filteredIndices.Count) {
                            $currentIndex = [Math]::Max(0, $filteredIndices.Count - 1)
                        }
                        Clear-ScreenSafe | Out-Null
                        $headerPos = Get-SafeCursorPosition
                        $script:headerPositionX = $headerPos.X
                        $script:headerPositionY = $headerPos.Y
                        Show-Header
                        Write-Host ""
                        $startPos = Get-SafeCursorPosition
                        $script:startPositionX = $startPos.X
                        $script:startPositionY = $startPos.Y
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                    }
                } else {
                    $char = $key.Character
                    if ($char -and $char -match '[ -~]') {  # Printable ASCII
                        $searchQuery += $char
                        Filter-Items -query $searchQuery
                        if ($currentIndex -ge $filteredIndices.Count) {
                            $currentIndex = [Math]::Max(0, $filteredIndices.Count - 1)
                        }
                        Clear-ScreenSafe | Out-Null
                        $headerPos = Get-SafeCursorPosition
                        $script:headerPositionX = $headerPos.X
                        $script:headerPositionY = $headerPos.Y
                        Show-Header
                        Write-Host ""
                        $startPos = Get-SafeCursorPosition
                        $script:startPositionX = $startPos.X
                        $script:startPositionY = $startPos.Y
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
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
                            Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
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
                Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                continue
            }
            
            # Main key handling
            switch ($key.VirtualKeyCode) {
                38 { # Up Arrow
                    if ($currentIndex -gt 0) {
                        $currentIndex--
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                    }
                }
                40 { # Down Arrow
                    if ($currentIndex -lt ($filteredIndices.Count - 1)) {
                        $currentIndex++
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                    }
                }
                33 { # PageUp
                    # Calculate page size as half the list (minimum 1)
                    # [Math]::Floor() rounds down to nearest integer
                    $pageSize = [Math]::Max(1, [Math]::Floor($filteredIndices.Count / 2))
                    $currentIndex = [Math]::Max(0, $currentIndex - $pageSize)
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                }
                34 { # PageDown
                    $pageSize = [Math]::Max(1, [Math]::Floor($filteredIndices.Count / 2))
                    # [Math]::Min() ensures we don't exceed array bounds
                    $currentIndex = [Math]::Min($filteredIndices.Count - 1, $currentIndex + $pageSize)
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                }
                74 { # J key (down)
                    if ($currentIndex -lt ($filteredIndices.Count - 1)) {
                        $currentIndex++
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                    }
                }
                75 { # K key (up)
                    if ($currentIndex -gt 0) {
                        $currentIndex--
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                    }
                }
                72 { # H key (go to first)
                    if ($currentIndex -gt 0) {
                        $currentIndex = 0
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                    }
                }
                76 { # L key (go to last)
                    if ($currentIndex -lt ($filteredIndices.Count - 1)) {
                        $currentIndex = $filteredIndices.Count - 1
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                    }
                }
                48 { # 0 key (go to first)
                    if ($filteredIndices.Count -gt 0) {
                        $currentIndex = 0
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                    }
                }
                191 { # / key (forward slash - enter search)
                    $searchMode = $true
                    $searchQuery = ""
                    Show-Header
                }
                63 { # ? key (question mark - toggle help)
                    $showHelp = -not $showHelp
                    Clear-ScreenSafe | Out-Null
                    $headerPos = Get-SafeCursorPosition
                    $headerPositionX = $headerPos.X
                    $headerPositionY = $headerPos.Y
                    Show-Header
                    Write-Host ""
                    $startPos = Get-SafeCursorPosition
                    $startPositionX = $startPos.X
                    $startPositionY = $startPos.Y
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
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
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                    }
                }
                83 { # S key (sort)
                    # Modulo operator (%) cycles: 0->1->2->0 (original->ascending->descending->original)
                    $sortMode = ($sortMode + 1) % 3
                    Save-SelectionState
                    Apply-Sort
                    $currentIndex = 0
                    Clear-ScreenSafe | Out-Null
                    $headerPos = Get-SafeCursorPosition
                    $headerPositionX = $headerPos.X
                    $headerPositionY = $headerPos.Y
                    Show-Header
                    Write-Host ""
                    $startPos = Get-SafeCursorPosition
                    $startPositionX = $startPos.X
                    $startPositionY = $startPos.Y
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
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
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                    } else {
                        # Just 'G' - jump to last
                        if ($filteredIndices.Count -gt 0) {
                            $currentIndex = $filteredIndices.Count - 1
                            Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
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
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                }
                68 { # D key (deselect all)
                    Save-SelectionState
                    foreach ($idx in $filteredIndices) {
                        $selected[$idx] = $false
                    }
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                }
                73 { # I key (invert selection)
                    Save-SelectionState
                    foreach ($idx in $filteredIndices) {
                        $selected[$idx] = -not $selected[$idx]
                    }
                    Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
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
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                        
                        # Auto-advance to next item if not at the end
                        if ($currentIndex -lt ($filteredIndices.Count - 1)) {
                            $currentIndex++
                            Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                        }
                    }
                }
                13 { # Enter
                    $done = $true
                }
                27 { # Esc
                    Clear-ScreenSafe | Out-Null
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
                            Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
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
                        try {
                            Set-Clipboard -Value $clipboardText
                        } catch {
                            # Clipboard may not be available on all systems
                        }
                        Write-ColoredOutput -Text "Copied $($selectedItems.Count) items to clipboard" -ForegroundColor Green
                        Start-Sleep -Milliseconds 500
                        Clear-ScreenSafe | Out-Null
                        $headerPos = Get-SafeCursorPosition
                        $script:headerPositionX = $headerPos.X
                        $script:headerPositionY = $headerPos.Y
                        Show-Header
                        Write-Host ""
                        $startPos = Get-SafeCursorPosition
                        $script:startPositionX = $startPos.X
                        $script:startPositionY = $startPos.Y
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                    }
                    # Check for Ctrl+S (save) - VirtualKeyCode 83 with ControlKey
                    elseif ($key.VirtualKeyCode -eq 83 -and $key.ControlKeyState -band 2) {
                        $selectedIndices = @()
                        for ($i = 0; $i -lt $selected.Count; $i++) {
                            if ($selected[$i]) { $selectedIndices += $i }
                        }
                        $selectedIndices | Out-File "selection.txt"
                        Write-ColoredOutput -Text "Selection saved to selection.txt" -ForegroundColor Green
                        Start-Sleep -Milliseconds 500
                        Clear-ScreenSafe | Out-Null
                        $headerPos = Get-SafeCursorPosition
                        $script:headerPositionX = $headerPos.X
                        $script:headerPositionY = $headerPos.Y
                        Show-Header
                        Write-Host ""
                        $startPos = Get-SafeCursorPosition
                        $script:startPositionX = $startPos.X
                        $script:startPositionY = $startPos.Y
                        Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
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
                            Write-ColoredOutput -Text "Selection loaded from selection.txt" -ForegroundColor Green
                            Start-Sleep -Milliseconds 500
                            Clear-ScreenSafe | Out-Null
                            $headerPos = Get-SafeCursorPosition
                            $script:headerPositionX = $headerPos.X
                            $script:headerPositionY = $headerPos.Y
                            Show-Header
                            Write-Host ""
                            $startPos = Get-SafeCursorPosition
                            $script:startPositionX = $startPos.X
                            $script:startPositionY = $startPos.Y
                            Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
                        } else {
                            Write-ColoredOutput -Text "File not found: selection.txt" -ForegroundColor Red
                            Start-Sleep -Milliseconds 500
                            Clear-ScreenSafe | Out-Null
                            $headerPos = Get-SafeCursorPosition
                            $script:headerPositionX = $headerPos.X
                            $script:headerPositionY = $headerPos.Y
                            Show-Header
                            Write-Host ""
                            $startPos = Get-SafeCursorPosition
                            $script:startPositionX = $startPos.X
                            $script:startPositionY = $startPos.Y
                            Show-Menu -highlightIndex $currentIndex -selectedState $selected -visibleIndices $filteredIndices -searchText $searchQuery -fgColor $adaptiveFgColor -bgColor $adaptiveBgColor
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
        Clear-ScreenSafe | Out-Null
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

on run argv
    set rootPath to item 1 of argv
    set rootFolder to POSIX file rootPath as alias
    set skyFile to POSIX file (rootPath & "/.background/sky.png") as alias
    tell application "Finder"
        set win to make new Finder window to rootFolder
        set wid to id of win
        try
            set win to Finder window id wid
            if (POSIX path of (target of win as alias)) is not (rootPath & "/") then error "Unexpected mount target"
            set current view of win to icon view
            set toolbar visible of win to false
            set statusbar visible of win to false
            set bounds of win to {140, 100, 860, 568}
            set opts to icon view options of win
            set arrangement of opts to not arranged
            set icon size of opts to 112
            set text size of opts to 15
            set label position of opts to bottom
            set background picture of opts to skyFile
            -- Wait for Finder's initial arrangement before setting positions.
            delay 2
            if (POSIX path of (target of win as alias)) is not (rootPath & "/") then error "Finder target changed"
            set position of item "Canopy.app" of target of win to {180, 219}
            set position of item "Applications" of target of win to {540, 219}
            delay 1
            if (POSIX path of (target of win as alias)) is not (rootPath & "/") then error "Finder target changed"
            close win
        on error msg number n
            try
                if (POSIX path of (target of win as alias)) is (rootPath & "/") then close win
            end try
            error msg number n
        end try
    end tell
end run

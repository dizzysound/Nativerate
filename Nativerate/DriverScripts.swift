//
//  DriverScripts.swift
//  Nativerate
//
//  The administrator AppleScripts that install and remove LSOutput.driver (VirtualOutputPlugin),
//  kept apart so scripts/tests/driver_scripts can run their shell commands against stubs.
//

enum DriverScripts {

    // Both end by restarting coreaudiod. Under SIP macOS (14.4 and later) refuses the kickstart
    // ("150: Operation not permitted"), so killall is the restart that works there; launchd brings
    // coreaudiod back. The parentheses keep a failed copy or removal from reaching either.

    /// Static AppleScript templates receiving all paths as `argv` items (zero shell or AppleScript string interpolation).
    static let install = """
    on run argv
        set srcPath to quoted form of (item 1 of argv)
        set dstPath to quoted form of (item 2 of argv)
        set stagedPath to quoted form of (item 3 of argv)
        set backupPath to quoted form of (item 4 of argv)
        set promptText to item 5 of argv
        set cmd to "/bin/rm -rf " & stagedPath & " " & backupPath & " && " & ¬
            "/usr/bin/ditto " & srcPath & " " & stagedPath & " && " & ¬
            "/usr/bin/xattr -cr " & stagedPath & " && " & ¬
            "/usr/sbin/chown -R root:wheel " & stagedPath & " && " & ¬
            "/bin/chmod -R a+rX " & stagedPath & " && " & ¬
            "( [ ! -e " & dstPath & " ] || /bin/mv " & dstPath & " " & backupPath & " ) && " & ¬
            "( /bin/mv " & stagedPath & " " & dstPath & " || ( [ ! -e " & backupPath & " ] || /bin/mv " & backupPath & " " & dstPath & "; exit 1 ) ) && " & ¬
            "/bin/rm -rf " & backupPath & " && " & ¬
            "( /bin/launchctl kickstart -kp system/com.apple.audio.coreaudiod || /usr/bin/killall coreaudiod )"
        do shell script cmd with administrator privileges with prompt promptText
    end run
    """

    static let remove = """
    on run argv
        set dstPath to quoted form of (item 1 of argv)
        set promptText to item 2 of argv
        set cmd to "/bin/rm -rf " & dstPath & " && ( /bin/launchctl kickstart -kp system/com.apple.audio.coreaudiod || /usr/bin/killall coreaudiod )"
        do shell script cmd with administrator privileges with prompt promptText
    end run
    """
}

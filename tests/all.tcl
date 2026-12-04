package require tcltest 2.5
::tcltest::configure -testdir \
        [file dirname [file normalize [info script]]]
::tcltest::configure {*}$::argv
set failed 0
proc ::tcltest::cleanupTestsHook {} {
  variable numTests
  incr ::failed $numTests(Failed)
}
::tcltest::runAllTests
exit [expr {$::failed > 0}]

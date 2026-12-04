# Runs every *.test file (each in its own process) and exits with status 1
# when a test fails or a test file exits with an error.
package require tcltest 2.5

::tcltest::configure -testdir [file dirname [file normalize [info script]]]
::tcltest::configure {*}$::argv

# capture the summary: runAllTests does not expose the files that errored
set fd [file tempfile summary]
close $fd
::tcltest::configure -outfile $summary

::tcltest::runAllTests

::tcltest::configure -outfile stdout
set fd [open $summary r]
set output [read $fd]
close $fd
file delete $summary
puts -nonewline $output

set failed [regexp -line {^(Test file error|Files with failing tests)|Failed\t[1-9]} $output]
exit $failed

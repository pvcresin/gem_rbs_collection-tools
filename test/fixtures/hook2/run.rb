require_relative "lib"
p Reg::Types.pub, Reg::Types.lazy?, Cache.load, Cache.new(1, 2).version
p Reg::Types.call_secret
$LOAD_PATH.unshift(__dir__)
require "lib2"
p Gen.new.size
p Reopen.new(1).get
p MF.guess(1)
require "mf3"
p MF3.guess(1)

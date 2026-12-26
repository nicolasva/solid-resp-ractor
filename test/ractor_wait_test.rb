# frozen_string_literal: true

require "rbconfig"
require "socket"
require "test_helper"

# On Ruby 3.3, IO#wait_readable can stop the whole process when it is called in
# a Ractor. See SolidRespRactor::Selectors::IOSelect.
class RactorWaitTest < Minitest::Test
  RUBY_33 = RUBY_VERSION.start_with?("3.3.")
  RACTORS = 3
  SECONDS = RUBY_33 ? 6 : 1

  def test_waits_with_select_on_ruby_33
    reader, writer = Socket.pair(:UNIX, :STREAM)
    waits = []
    %i[wait_readable wait_writable].each do |name|
      reader.define_singleton_method(name) do |timeout|
        waits << name
        super(timeout)
      end
    end
    selector = SolidRespRactor::Selectors::IOSelect

    refute selector.wait(reader, :read, 0.001)
    assert selector.wait(reader, :write, 0.001)
    writer.write("+OK\r\n")
    assert selector.wait(reader, :read, 1)
    assert_equal RUBY_33 ? [] : %i[wait_readable wait_writable wait_readable], waits
  ensure
    reader&.close
    writer&.close
  end

  # A process that stands still cannot be interrupted from inside: the Ractors
  # run in a process of their own, which reports its progress.
  def test_ractors_that_wait_for_replies_do_not_stop_the_process
    progress, output = IO.pipe
    child = spawn(RbConfig.ruby, "-W0", "-I", File.expand_path("../lib", __dir__), "-e", PING_PONG, RACTORS.to_s, out: output)
    output.close
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + SECONDS
    replies = 0
    while Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
      assert progress.wait_readable(5), "the process stands still after #{replies} replies"
      replies += 100 * progress.read_nonblock(65_536).bytesize
    end

    assert_operator replies, :>=, 1_000
  ensure
    Process.kill(:KILL, child)
    Process.wait(child)
    progress&.close
  end

  PING_PONG = <<~RUBY
    require "socket"
    require "solid_resp_ractor"
    $stdout.sync = true
    pairs = Array.new(Integer(ARGV[0])) { UNIXSocket.pair }
    servers = fork do
      pairs.each { |client, _| client.close }
      pairs.map { |_, server| Thread.new { loop { server.readpartial(64) && server.write("+PONG\\r\\n") } } }.each(&:join)
    rescue EOFError
      nil
    end
    pairs.each { |client, server| server.close }
    pairs.each do |client, _|
      Ractor.new(client.fileno) do |fd|
        socket = UNIXSocket.for_fd(fd)
        progress = IO.for_fd(1, "w", autoclose: false)
        reader = SolidRespRactor::Reader.new(socket, read_timeout: 5)
        loop do
          100.times do
            socket.write_nonblock("*1\\r\\n$4\\r\\nPING\\r\\n")
            raise "wrong reply" unless reader.read == "PONG"
          end
          progress.write_nonblock(".")
        end
      end
    end
    Process.wait(servers)
  RUBY
  private_constant :PING_PONG
end

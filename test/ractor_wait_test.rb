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

  # Tells which methods IOSelect has called to wait.
  WAITS = Ractor.make_shareable(proc do
    reader, writer = Socket.pair(:UNIX, :STREAM)
    waits = []
    %i[wait_readable wait_writable].each do |name|
      reader.define_singleton_method(name) do |timeout|
        waits << name
        super(timeout)
      end
    end
    selector = SolidRespRactor::Selectors::IOSelect
    raise "it cannot be readable" if selector.wait(reader, :read, 0.001)
    raise "it must be writable" unless selector.wait(reader, :write, 0.001)

    writer.write("+OK\r\n")
    raise "it must be readable" unless selector.wait(reader, :read, 1)
    waits
  ensure
    reader&.close
    writer&.close
  end)
  private_constant :WAITS

  def test_waits_with_select_on_ruby_33_except_in_the_main_ractor
    methods = %i[wait_readable wait_writable wait_readable]
    ractor = Ractor.new(WAITS, &:call)

    assert_equal methods, WAITS.call
    assert_equal RUBY_33 ? [] : methods, ractor.respond_to?(:value) ? ractor.value : ractor.take
  end

  # A listener without a timeout ends this way.
  def test_a_reader_notices_that_another_thread_closes_its_io
    client, server = Socket.pair(:UNIX, :STREAM)
    reader = SolidRespRactor::Reader.new(client)
    thread = Thread.new { reader.read }
    thread.report_on_exception = false
    sleep 0.01 until thread.status == "sleep"
    sleep 0.05
    client.close

    assert_raises(SolidRespRactor::ConnectionError) { thread.join(5) || flunk("the reader is still blocked") }
  ensure
    thread&.kill
    server&.close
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

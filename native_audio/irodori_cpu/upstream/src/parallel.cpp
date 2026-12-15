#include "parallel.h"

#include <atomic>
#include <condition_variable>
#include <mutex>
#include <thread>
#include <vector>

namespace irodori {

namespace {

thread_local bool t_in_parallel = false;

/**
 * Threads kept for every parallel_for: starting and joining them on each call, hundreds of times a sentence, took 3 to
 * 5% of a short sentence's time on the development machine (2026-12-13). The workers sleep on a condition variable
 * rather than spin, since a spinning thread spends the CPU quota of a container such as Muse's.
 */
class Pool {
public:
    ~Pool() {
        {
            std::lock_guard<std::mutex> lock(m_);
            stop_ = true;
        }
        wake_.notify_all();
        for (std::thread & t : threads_) t.join();
    }

    void run(int64_t n, int workers, void (*call)(void *, int64_t), void * ctx) {
        // One job at a time; another thread's job waits for it.
        std::lock_guard<std::mutex> job(job_);
        const int helpers = workers - 1;
        {
            std::lock_guard<std::mutex> lock(m_);
            while ((int) threads_.size() < helpers) threads_.emplace_back([this, id = (int) threads_.size()] { loop(id); });
            call_ = call;
            ctx_ = ctx;
            n_ = n;
            helpers_ = helpers;
            next_.store(0, std::memory_order_relaxed);
            active_.store(helpers, std::memory_order_relaxed);
            generation_++;
        }
        wake_.notify_all();
        t_in_parallel = true;
        for (int64_t i; (i = next_.fetch_add(1, std::memory_order_relaxed)) < n;) call(ctx, i);
        t_in_parallel = false;
        std::unique_lock<std::mutex> lock(m_);
        done_.wait(lock, [this] { return active_.load(std::memory_order_acquire) == 0; });
    }

private:
    void loop(int id) {
        t_in_parallel = true;
        uint64_t seen = 0;
        std::unique_lock<std::mutex> lock(m_);
        for (;;) {
            wake_.wait(lock, [&] { return stop_ || generation_ != seen; });
            if (stop_) return;
            seen = generation_;
            if (id >= helpers_) continue;
            void (*call)(void *, int64_t) = call_;
            void * ctx = ctx_;
            const int64_t n = n_;
            lock.unlock();
            for (int64_t i; (i = next_.fetch_add(1, std::memory_order_relaxed)) < n;) call(ctx, i);
            lock.lock();
            if (active_.fetch_sub(1, std::memory_order_acq_rel) == 1) done_.notify_one();
        }
    }

    std::mutex job_, m_;
    std::condition_variable wake_, done_;
    std::vector<std::thread> threads_;
    void (*call_)(void *, int64_t) = nullptr;
    void * ctx_ = nullptr;
    int64_t n_ = 0;
    int helpers_ = 0;
    uint64_t generation_ = 0;
    bool stop_ = false;
    std::atomic<int64_t> next_{0};
    std::atomic<int> active_{0};
};

Pool & pool() {
    static Pool p;
    return p;
}

}  // namespace

bool in_parallel() { return t_in_parallel; }

void run_parallel(int64_t n, int workers, void (*call)(void * ctx, int64_t i), void * ctx) { pool().run(n, workers, call, ctx); }

}  // namespace irodori

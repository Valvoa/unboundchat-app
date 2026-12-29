// SPDX-License-Identifier: MIT
#ifndef UNBOUNDCHAT_SERIAL_TASK_QUEUE_H_
#define UNBOUNDCHAT_SERIAL_TASK_QUEUE_H_

#include <gio/gio.h>
#include <functional>
#include <utility>

// The plugin stores a whole JSON keyring per write. Serialize all operations,
// including reads, to preserve dispatch order and avoid lost updates. GTask
// returns completion to the dispatcher's main context; no Flutter API runs in
// the worker. Tasks own their captures until completion, including after close.
class SerialTaskQueue {
 public:
  SerialTaskQueue() : pool_(g_thread_pool_new(Run, nullptr, 1, FALSE, nullptr)) {}
  ~SerialTaskQueue() { g_thread_pool_free(pool_, FALSE, FALSE); }
  SerialTaskQueue(const SerialTaskQueue&) = delete;
  SerialTaskQueue& operator=(const SerialTaskQueue&) = delete;

  void Submit(std::function<void()> work, std::function<void()> complete) {
    auto* item = new Item{std::move(work), std::move(complete)};
    auto* task = g_task_new(nullptr, nullptr, Done, nullptr);
    g_task_set_task_data(task, item, [](gpointer data) {
      delete static_cast<Item*>(data);
    });
    g_thread_pool_push(pool_, task, nullptr);
  }

 private:
  struct Item {
    std::function<void()> work;
    std::function<void()> complete;
  };
  static void Run(gpointer data, gpointer) {
    auto* task = G_TASK(data);
    static_cast<Item*>(g_task_get_task_data(task))->work();
    g_task_return_boolean(task, TRUE);
    g_object_unref(task);
  }
  static void Done(GObject*, GAsyncResult* result, gpointer) {
    static_cast<Item*>(g_task_get_task_data(G_TASK(result)))->complete();
  }
  GThreadPool* pool_;
};

#endif  // UNBOUNDCHAT_SERIAL_TASK_QUEUE_H_

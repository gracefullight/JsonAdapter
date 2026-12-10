export const format = {
  /**
   * innerJoin merges two result sets on a shared column.
   * @param left   left table
   * @param right  right table
   * @param by     join column
   * @param select columns to pick
   * @param omit   when set, excludes the select columns instead
   */
  innerJoin<T extends Record<string, unknown>>(
    left: T[],
    right: T[],
    by: keyof T & string,
    select?: string[],
    omit?: boolean | number,
  ): T[] {
    const together: Record<string, T> & T[] = [] as unknown as Record<
      string,
      T
    > &
      T[];
    let length = 0;
    let selected: Record<string, 1> | null = null;
    if (select) {
      selected = {};
      select.forEach((x) => {
        (selected as Record<string, 1>)[x] = 1;
      });
    }

    function fields(it: T): Record<string, 1> {
      const f: Record<string, 1> = {};
      let k: string;
      for (k in it) {
        if (!selected) {
          f[k] = 1;
          continue;
        }

        if (omit ? !selected[k] : selected[k]) {
          f[k] = 1;
        }
      }
      return f;
    }

    function add(it: T): void {
      const keyValue = it[by];
      if (keyValue === undefined || keyValue === null) {
        return;
      }
      const pkey = '.' + String(keyValue);
      let pobj = (together as Record<string, T>)[pkey];
      if (!pobj) {
        pobj = {} as T;
        (together as Record<string, T>)[pkey] = pobj;
        (together as unknown as T[])[length++] = pobj;
      }
      for (const k in fields(it)) {
        (pobj as Record<string, unknown>)[k] = it[k];
      }
    }

    left.map(add);
    right.map(add);
    return together as unknown as T[];
  },
};

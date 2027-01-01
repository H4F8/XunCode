export const habits = [
  { name: 'Reading', days: 12 },
  { name: 'Running', days: 8 },
  { name: 'Sketching', days: 5 }
];

export function progress(days, goal = 14) {
  return Math.min(Math.round(days / goal * 100), 100);
}

for (const habit of habits) {
  const percent = progress(habit.days);
  console.log(habit.name + ' · ' + percent + '%');
}
